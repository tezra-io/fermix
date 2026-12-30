defmodule FermixCore.Capabilities.MCP.SupervisorTest do
  use ExUnit.Case, async: false

  alias FermixCore.Capabilities.MCP.Naming
  alias FermixCore.Capabilities.MCP.RuntimeStatus
  alias FermixCore.Capabilities.MCP.Supervisor, as: McpSupervisor
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Sandbox.Config, as: SandboxConfig

  defmodule StubCaller do
    @behaviour FermixCore.Capabilities.MCP.Caller

    @impl true
    def call_tool(_source_id, _tool, _args, _context), do: {:ok, "stub-response"}
  end

  defmodule HappyDiscoverer do
    @behaviour FermixCore.Capabilities.MCP.Discoverer

    @impl true
    def server_info(_client), do: nil

    @impl true
    def list_tools(_client) do
      {:ok,
       [
         %{name: "create_issue", description: "Create issue.", input_schema: %{}},
         %{name: "list_issues", description: "List issues.", input_schema: %{}}
       ]}
    end
  end

  defmodule SadDiscoverer do
    @behaviour FermixCore.Capabilities.MCP.Discoverer

    @impl true
    def server_info(_client), do: nil

    @impl true
    def list_tools(_client), do: {:error, :transport_closed}
  end

  # Always fails, and reports each attempt to the pid passed as the client. Lets
  # a test count how many times discovery re-runs before the subtree quarantines.
  defmodule CountingSadDiscoverer do
    @behaviour FermixCore.Capabilities.MCP.Discoverer

    @impl true
    def server_info(_client), do: nil

    @impl true
    def list_tools(reporter) when is_pid(reporter) do
      send(reporter, :broken_discovery_attempt)
      {:error, :transport_closed}
    end
  end

  defmodule FakeAnubis do
    @moduledoc false
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])

    @impl true
    def init(opts) do
      send(opts[:reporter], {:fake_anubis_started, opts})
      {:ok, opts}
    end
  end

  defmodule RecordingAnubisStarter do
    @moduledoc false
    @behaviour FermixCore.Capabilities.MCP.AnubisStarter

    @impl true
    def child_specs_for(server, _config) do
      reporter = Map.get(server, :reporter)

      case Map.get(server, :command) do
        cmd when is_binary(cmd) and cmd != "" and is_pid(reporter) ->
          send(reporter, {:anubis_starter_invoked, server})

          client_name = :"recording_anubis_client_#{server.name}"

          base_opts = [
            name: client_name,
            reporter: reporter,
            command: cmd,
            args: Map.get(server, :args, []),
            env: Map.get(server, :env, %{})
          ]

          spec =
            Supervisor.child_spec({FakeAnubis, base_opts},
              id: {:fake_anubis, server.name},
              restart: :permanent
            )

          %{children: [spec], client_name: client_name}

        _ ->
          %{children: [], client_name: nil}
      end
    end
  end

  # Holds the caller where a restart builds its server's children, inside the
  # turn it took, until the test lets it go on.
  defmodule HeldStarter do
    @moduledoc false
    @behaviour FermixCore.Capabilities.MCP.AnubisStarter

    @impl true
    def child_specs_for(%{reporter: reporter}, _config) do
      send(reporter, {:held, self()})

      receive do
        :go_on -> %{children: [], client_name: nil}
      after
        30_000 -> raise "the test never let the start go on"
      end
    end
  end

  # Answers the three supervisor calls `stop_server/3` makes, and reports a
  # child that never dies — the case a stop must refuse to call proven.
  defmodule WedgedSupervisor do
    @moduledoc false
    use GenServer

    def start_link(child_pid), do: GenServer.start_link(__MODULE__, child_pid)

    @impl true
    def init(child_pid), do: {:ok, child_pid}

    @impl true
    def handle_call(:which_children, _from, child_pid) do
      children = [{{:mcp_server_supervisor, {:plugin, "acme"}, 1}, child_pid, :supervisor, []}]
      {:reply, children, child_pid}
    end

    def handle_call({:terminate_child, _id}, _from, child_pid), do: {:reply, :ok, child_pid}
    def handle_call({:delete_child, _id}, _from, child_pid), do: {:reply, :ok, child_pid}
  end

  # One remote server, end to end, with the transport replaced by canned
  # responses: no socket, no TLS chain, no DNS answer, no subprocess.
  defmodule RemoteFixture do
    @moduledoc false

    alias FermixCore.Plugins.CanonicalJson

    defmodule Transport do
      @moduledoc false

      def open(endpoint, opts),
        do: {:ok, %{agent: Keyword.fetch!(opts, :agent), endpoint: endpoint}}

      def request(conn, _method, _headers, _body, _timeout_ms) do
        conn.agent
        |> Agent.get_and_update(fn
          [next | rest] -> {next, rest}
          [] -> {{:ok, %{status: 200, headers: [], body: {:empty, ""}}}, []}
        end)
        |> case do
          {:ok, response} -> {:ok, conn, response}
          {:error, reason} -> {:error, conn, reason}
        end
      end

      def close(_conn), do: :ok
    end

    defmodule Starter do
      @moduledoc false
      @behaviour FermixCore.Capabilities.MCP.AnubisStarter

      alias FermixCore.Capabilities.MCP.Remote.Owner, as: RemoteOwner

      @impl true
      def child_specs_for(%{transport: :streamable_http} = server, config) do
        name = RemoteOwner.name_for(server.source_id)

        spec =
          Supervisor.child_spec(
            {RemoteOwner,
             [
               name: name,
               spec: server,
               runtime_status: Map.get(config, :runtime_status),
               transport: FermixCore.Capabilities.MCP.SupervisorTest.RemoteFixture.Transport,
               connect_opts: [agent: Map.fetch!(server, :agent)],
               resolver: fn "acme" -> "acme_pat_canary_do_not_leak" end
             ]},
            id: {:remote_owner, server.source_id},
            restart: :transient,
            significant: true
          )

        %{children: [spec], client_name: name}
      end

      def child_specs_for(_server, _config), do: %{children: [], client_name: nil}
    end

    def start_agent(mode \\ :ok) do
      {:ok, agent} = Agent.start(fn -> responses(mode) end)
      agent
    end

    def spec(agent) do
      %{
        source_id: {:plugin, "acme"},
        name: "acme",
        transport: :streamable_http,
        protocol_version: "2025-06-18",
        base_url: "https://mcp.acme.example",
        mcp_path: "/mcp",
        auth_ref: %{type: :plugin_secret, plugin: "acme"},
        name_mode: :preserve,
        selected_profile: "retrieval",
        resource_scope: %{kind: :single_workspace, argument: "workspaceId", id: "ws_opaque"},
        allowed_tools: %{
          "acme_search" => tool_facts("acme_search"),
          "acme_get_note" => tool_facts("acme_get_note")
        },
        budgets: %{"agent_turn_calls" => 20, "agent_turn_paginated_calls" => 5},
        result_contract: %{
          "kind" => "json_boolean",
          "success_field" => "ok",
          "status_field" => "status",
          "message_field" => "message"
        },
        tools_overrides: %{},
        capability_metadata: %{plugin_owned?: true, plugin: "acme", category: :plugin},
        agent: agent
      }
    end

    # The signed descriptor facts for the two tools the fixture serves. The
    # digest is computed from the same `inputSchema` the fixture returns, so the
    # contract check passes for exactly this fixture and no other.
    defp tool_facts(name) do
      {:ok, digest} = CanonicalJson.descriptor_digest(name, %{}, nil, nil)

      %{
        description: "The signed #{name} description.",
        read_only: true,
        replay_safe: true,
        required_credential_scope: "read",
        descriptor_sha256: digest,
        collection_policy: nil,
        argument_guards: []
      }
    end

    defp responses(:unauthorized), do: [json(401, %{})]

    defp responses(:ok) do
      [
        json(200, %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "result" => %{"protocolVersion" => "2025-06-18", "capabilities" => %{}}
        }),
        {:ok, %{status: 202, headers: [], body: {:empty, ""}}},
        json(200, %{
          "jsonrpc" => "2.0",
          "id" => 2,
          "result" => %{
            "tools" => [
              %{"name" => "acme_search", "description" => "Search", "inputSchema" => %{}},
              %{"name" => "acme_get_note", "description" => "Read", "inputSchema" => %{}}
            ]
          }
        })
      ]
    end

    defp json(status, body) do
      {:ok,
       %{
         status: status,
         headers: [{"content-type", "application/json"}],
         body: {:json, Jason.encode!(body)}
       }}
    end
  end

  setup do
    Naming.init()
    suffix = System.unique_integer([:positive])
    sandbox = Application.get_env(:fermix_core, :sandbox)
    pass_token = System.get_env("FERMIX_MCP_PASS_TOKEN")

    cap_registry =
      start_supervised!(
        {CapabilityRegistry, name: :"mcp_sup_cap_reg_#{suffix}"},
        id: :"mcp_sup_cap_reg_child_#{suffix}"
      )

    on_exit(fn ->
      restore_sandbox(sandbox)
      restore_env("FERMIX_MCP_PASS_TOKEN", pass_token)

      case :ets.whereis(Naming) do
        :undefined -> :ok
        tid -> :ets.delete_all_objects(tid)
      end
    end)

    %{cap_registry: cap_registry, suffix: suffix}
  end

  test "boots a healthy server and exposes its discovered tools as capabilities", %{
    cap_registry: cap_registry,
    suffix: suffix
  } do
    {:ok, _} =
      start_supervised(
        {McpSupervisor,
         [
           name: :"mcp_sup_happy_#{suffix}",
           serve?: true,
           mcp_registry: :"mcp_sup_happy_reg_#{suffix}",
           capability_registry: cap_registry,
           servers: [
             %{
               name: "github",
               discoverer: HappyDiscoverer,
               caller: StubCaller
             }
           ]
         ]},
        id: :mcp_supervisor_happy_test
      )

    assert eventually(fn ->
             names =
               cap_registry
               |> CapabilityRegistry.list(kind: :mcp)
               |> Enum.map(& &1.name)
               |> Enum.sort()

             names == ["mcp_github_create_issue", "mcp_github_list_issues"]
           end)
  end

  test "an unhealthy server's restart loop does not bring down healthy peers", %{
    cap_registry: cap_registry,
    suffix: suffix
  } do
    Process.flag(:trap_exit, true)

    sup_name = :"mcp_sup_mixed_#{suffix}"

    {:ok, sup_pid} =
      McpSupervisor.start_link(
        name: sup_name,
        serve?: true,
        mcp_registry: :"mcp_sup_mixed_reg_#{suffix}",
        capability_registry: cap_registry,
        servers: [
          %{
            name: "github",
            discoverer: HappyDiscoverer,
            caller: StubCaller
          },
          %{
            name: "broken",
            discoverer: SadDiscoverer,
            caller: StubCaller
          }
        ]
      )

    on_exit(fn ->
      if Process.alive?(sup_pid), do: Process.exit(sup_pid, :shutdown)
    end)

    assert eventually(fn ->
             "mcp_github_create_issue" in cap_names(cap_registry)
           end)

    assert Process.alive?(sup_pid)
    refute Enum.any?(cap_names(cap_registry), &String.starts_with?(&1, "mcp_broken_"))
  end

  test "a server that gives up on discovery is quarantined after ONE cycle, not respawned", %{
    cap_registry: cap_registry,
    suffix: suffix
  } do
    # Production incident: a permanently-unreachable MCP server (obsidian, whose
    # vault path did not exist) logged "giving up" but was a :permanent child, so
    # it respawned forever — ~20-40 node spawns/min feeding the machine load. The
    # give-up must be terminal for the boot: after the server exhausts its
    # discovery retries once, its whole subtree (client + discovery) is torn down
    # and NOT respawned until an explicit reload. `:permanent` re-ran discovery
    # ~4x (until the sub-supervisor's restart intensity tripped); the fix stops
    # it after the first cycle, which its first-connection window ends.
    Process.flag(:trap_exit, true)
    sup_name = :"mcp_sup_giveup_#{suffix}"
    reporter = self()

    {:ok, sup_pid} =
      McpSupervisor.start_link(
        name: sup_name,
        serve?: true,
        mcp_registry: :"mcp_sup_giveup_reg_#{suffix}",
        capability_registry: cap_registry,
        servers: [
          %{name: "github", discoverer: HappyDiscoverer, caller: StubCaller},
          %{
            name: "broken",
            source_id: {:plugin, "broken"},
            discoverer: CountingSadDiscoverer,
            caller: StubCaller,
            client: reporter,
            first_connection_ms: 0,
            retry_base_ms: 1
          }
        ]
      )

    on_exit(fn -> if Process.alive?(sup_pid), do: Process.exit(sup_pid, :shutdown) end)

    # Exactly one discovery cycle runs, then silence — no respawn re-attempts.
    assert_receive :broken_discovery_attempt
    refute_receive :broken_discovery_attempt, 300

    # The broken subtree is gone; the healthy peer and top supervisor are intact.
    assert server_child_pid(sup_name, :plugin, "broken") == nil
    assert Process.alive?(sup_pid)
    assert eventually(fn -> "mcp_github_create_issue" in cap_names(cap_registry) end)
  end

  test "spawns the configured Anubis starter once per server with command/args/env", %{
    cap_registry: cap_registry,
    suffix: suffix
  } do
    {:ok, _} =
      start_supervised(
        {McpSupervisor,
         [
           name: :"mcp_sup_anubis_#{suffix}",
           serve?: true,
           mcp_registry: :"mcp_sup_anubis_reg_#{suffix}",
           capability_registry: cap_registry,
           anubis_starter: RecordingAnubisStarter,
           servers: [
             %{
               name: "github",
               discoverer: HappyDiscoverer,
               caller: StubCaller,
               command: "npx",
               args: ["-y", "@modelcontextprotocol/server-github"],
               env: %{"TOKEN" => "secret"},
               reporter: self()
             }
           ]
         ]},
        id: :mcp_supervisor_anubis_test
      )

    assert_receive {:anubis_starter_invoked, server}
    assert server.command == "npx"
    assert server.args == ["-y", "@modelcontextprotocol/server-github"]
    assert server.env["TOKEN"] == "secret"

    assert_receive {:fake_anubis_started, opts}
    assert opts[:command] == "npx"
    assert opts[:env]["TOKEN"] == "secret"
  end

  # An OTP child spec is kept for the child's lifetime and printed in crash
  # reports, so a value the daemon passes on is read by the process that starts
  # the program (`StdioTransport`), never put into the spec here.
  test "a value the daemon passes on is never in the spec", ctx do
    System.put_env("FERMIX_MCP_PASS_TOKEN", "from-env")
    sandbox = SandboxConfig.normalize(env: [allow: ["FERMIX_MCP_PASS_TOKEN"]])
    Application.put_env(:fermix_core, :sandbox, sandbox)

    server = %{
      name: "github",
      source_id: {:plugin, "github"},
      transport: :stdio,
      discoverer: HappyDiscoverer,
      caller: StubCaller,
      command: "npx",
      env: %{"LITERAL" => "kept"},
      pass_env: ["FERMIX_MCP_PASS_TOKEN"],
      reporter: self()
    }

    {:ok, _} =
      start_supervised(
        {McpSupervisor,
         [
           name: :"mcp_sup_pass_env_#{ctx.suffix}",
           serve?: true,
           mcp_registry: :"mcp_sup_pass_env_reg_#{ctx.suffix}",
           capability_registry: ctx.cap_registry,
           anubis_starter: RecordingAnubisStarter,
           servers: [server]
         ]},
        id: :mcp_supervisor_pass_env_test
      )

    assert_receive {:anubis_starter_invoked, started}
    assert started.env == %{"LITERAL" => "kept"}
    assert started.pass_env == ["FERMIX_MCP_PASS_TOKEN"]
    refute inspect(started) =~ "from-env"
  end

  test "a plugin-owned server registers tools under its <plugin>_ prefix with merged metadata",
       %{cap_registry: cap_registry, suffix: suffix} do
    {:ok, _} =
      start_supervised(
        {McpSupervisor,
         [
           name: :"mcp_sup_prefix_#{suffix}",
           serve?: true,
           mcp_registry: :"mcp_sup_prefix_reg_#{suffix}",
           capability_registry: cap_registry,
           servers: [
             %{
               name: "obsidian",
               prefix: "obsidian_",
               capability_metadata: %{
                 plugin_owned?: true,
                 plugin: "obsidian",
                 category: :plugin
               },
               discoverer: HappyDiscoverer,
               caller: StubCaller
             }
           ]
         ]},
        id: :mcp_supervisor_prefix_test
      )

    assert eventually(fn ->
             cap_names(cap_registry) |> Enum.sort() ==
               ["obsidian_create_issue", "obsidian_list_issues"]
           end)

    {:ok, cap} = CapabilityRegistry.find(cap_registry, "obsidian_create_issue")
    assert cap.metadata.plugin_owned? == true
    assert cap.metadata.plugin == "obsidian"
    assert cap.metadata.category == :plugin
    assert cap.metadata.mcp_server == "obsidian"
  end

  describe "reload/2" do
    test "starts added servers, stops removed ones, keeps unchanged children", %{
      cap_registry: cap_registry,
      suffix: suffix
    } do
      reg_name = :"mcp_sup_reload_reg_#{suffix}"
      server_a = %{name: "alpha", discoverer: HappyDiscoverer, caller: StubCaller}
      server_b = %{name: "beta", discoverer: HappyDiscoverer, caller: StubCaller}

      reload_opts = [
        capability_registry: cap_registry,
        mcp_registry: reg_name
      ]

      sup =
        start_supervised!(
          {McpSupervisor,
           [
             name: :"mcp_sup_reload_#{suffix}",
             serve?: true,
             mcp_registry: reg_name,
             capability_registry: cap_registry,
             servers: [server_a]
           ]},
          id: :mcp_supervisor_reload_test
        )

      pid_a = server_child_pid(sup, "alpha")
      assert is_pid(pid_a)

      assert {:ok, summary} =
               McpSupervisor.reload(sup, [{:servers, [server_a, server_b]} | reload_opts])

      assert summary.started == ["beta"]
      assert summary.stopped == []
      assert summary.unchanged == ["alpha"]
      assert server_child_pid(sup, "alpha") == pid_a
      assert is_pid(server_child_pid(sup, "beta"))

      assert {:ok, summary2} = McpSupervisor.reload(sup, [{:servers, [server_b]} | reload_opts])
      assert summary2.stopped == ["alpha"]
      assert summary2.started == []
      assert summary2.unchanged == ["beta"]
      assert server_child_pid(sup, "alpha") == nil
    end

    # The disable path (M8.1 §4.5 gap 3): a removed server's child is stopped
    # by the supervisor — an exit signal, not GenServer.stop/2 — and its
    # capabilities must be unregistered by terminate/2, which only runs if
    # the server traps exits.
    test "stopping a removed server unregisters its capabilities", %{
      cap_registry: cap_registry,
      suffix: suffix
    } do
      reg_name = :"mcp_sup_reload_teardown_reg_#{suffix}"

      server = %{
        name: "obsidian",
        prefix: "obsidian_",
        discoverer: HappyDiscoverer,
        caller: StubCaller
      }

      reload_opts = [capability_registry: cap_registry, mcp_registry: reg_name]

      sup =
        start_supervised!(
          {McpSupervisor,
           [
             name: :"mcp_sup_reload_teardown_#{suffix}",
             serve?: true,
             mcp_registry: reg_name,
             capability_registry: cap_registry,
             servers: [server]
           ]},
          id: :mcp_supervisor_reload_teardown_test
        )

      assert eventually(fn ->
               Enum.sort(cap_names(cap_registry)) ==
                 ["obsidian_create_issue", "obsidian_list_issues"]
             end)

      assert {:ok, %{stopped: ["obsidian"]}} =
               McpSupervisor.reload(sup, [{:servers, []} | reload_opts])

      assert eventually(fn -> cap_names(cap_registry) == [] end)
    end

    test "a changed spec restarts the server; an identical spec does not", %{
      cap_registry: cap_registry,
      suffix: suffix
    } do
      reg_name = :"mcp_sup_reload_chg_reg_#{suffix}"
      server = %{name: "alpha", discoverer: HappyDiscoverer, caller: StubCaller}

      reload_opts = [capability_registry: cap_registry, mcp_registry: reg_name]

      sup =
        start_supervised!(
          {McpSupervisor,
           [
             name: :"mcp_sup_reload_chg_#{suffix}",
             serve?: true,
             mcp_registry: reg_name,
             capability_registry: cap_registry,
             servers: [server]
           ]},
          id: :mcp_supervisor_reload_changed_test
        )

      pid = server_child_pid(sup, "alpha")

      assert {:ok, %{unchanged: ["alpha"]}} =
               McpSupervisor.reload(sup, [{:servers, [server]} | reload_opts])

      assert server_child_pid(sup, "alpha") == pid

      changed = Map.put(server, :env, %{"NEW" => "value"})

      assert {:ok, summary} = McpSupervisor.reload(sup, [{:servers, [changed]} | reload_opts])
      assert summary.stopped == ["alpha"]
      assert summary.started == ["alpha"]
      new_pid = server_child_pid(sup, "alpha")
      assert is_pid(new_pid) and new_pid != pid
    end

    # M74 E2: a tool switch is not a restart. The overrides are out of the child
    # id, so the subtree and its client (the server's own program) keep running
    # and only the process that registers the tools is replaced; its own child
    # spec carries the switch, so a later restart of the subtree keeps it.
    test "a switched tool keeps the server running and leaves or rejoins the agent's tools", %{
      cap_registry: cap_registry,
      suffix: suffix
    } do
      reg_name = :"mcp_sup_retool_reg_#{suffix}"
      client_name = :recording_anubis_client_alpha

      server = %{
        name: "alpha",
        command: "fake-server",
        reporter: self(),
        discoverer: HappyDiscoverer,
        caller: StubCaller,
        tools_overrides: %{}
      }

      off = %{server | tools_overrides: %{"create_issue" => %{hidden_from_agent?: true}}}

      opts = [
        capability_registry: cap_registry,
        mcp_registry: reg_name,
        anubis_starter: RecordingAnubisStarter
      ]

      sup =
        start_supervised!(
          {McpSupervisor,
           [name: :"mcp_sup_retool_#{suffix}", serve?: true, servers: [server]] ++ opts},
          id: :mcp_supervisor_retool_test
        )

      both = ["mcp_alpha_create_issue", "mcp_alpha_list_issues"]
      assert eventually(fn -> Enum.sort(cap_names(cap_registry)) == both end, 10_000)
      subtree = server_child_pid(sup, "alpha")
      client = Process.whereis(client_name)
      registration = registration_pid(subtree, "alpha")

      assert {:ok, %{unchanged: ["alpha"], started: [], stopped: [], failed: []}} =
               McpSupervisor.reload(sup, [{:servers, [off]} | opts])

      assert eventually(fn -> cap_names(cap_registry) == ["mcp_alpha_list_issues"] end, 10_000)
      assert hidden?(cap_registry, "mcp_alpha_create_issue")
      assert server_child_pid(sup, "alpha") == subtree
      assert Process.whereis(client_name) == client
      assert registration_pid(subtree, "alpha") != registration

      switched = registration_pid(subtree, "alpha")
      ref = Process.monitor(client)
      Process.exit(client, :kill)
      assert_receive {:DOWN, ^ref, :process, ^client, :killed}

      assert eventually(
               fn ->
                 registration_pid(subtree, "alpha") not in [nil, switched] and
                   hidden?(cap_registry, "mcp_alpha_create_issue")
               end,
               10_000
             )

      assert {:ok, %{unchanged: ["alpha"], failed: []}} =
               McpSupervisor.reload(sup, [{:servers, [server]} | opts])

      assert eventually(fn -> Enum.sort(cap_names(cap_registry)) == both end, 10_000)
      assert server_child_pid(sup, "alpha") == subtree
    end

    # The supervisor starts the TOML servers that are startable: a disabled one
    # is kept in the file and not started, and so is one that names no command.
    # (An enabled `http` one starts on the remote rail: `OperatorRemoteTest`.)
    test "only startable TOML servers are started", %{cap_registry: cap_registry, suffix: suffix} do
      previous = Application.get_env(:fermix_core, :mcp_servers)
      on_exit(fn -> Application.put_env(:fermix_core, :mcp_servers, previous || []) end)

      stub = %{
        command: "fake-server",
        reporter: self(),
        discoverer: HappyDiscoverer,
        caller: StubCaller,
        tools_overrides: %{},
        env_secrets: []
      }

      Application.put_env(:fermix_core, :mcp_servers, [
        Map.merge(stub, %{name: "on", transport: :stdio, enabled?: true}),
        Map.merge(stub, %{name: "off", transport: :stdio, enabled?: false}),
        Map.merge(stub, %{name: "bare", transport: :stdio, enabled?: true, command: nil})
      ])

      sup =
        start_supervised!(
          {McpSupervisor,
           [
             name: :"mcp_sup_startable_#{suffix}",
             serve?: true,
             mcp_registry: :"mcp_sup_startable_reg_#{suffix}",
             capability_registry: cap_registry,
             anubis_starter: RecordingAnubisStarter
           ]},
          id: :mcp_supervisor_startable_test
        )

      assert is_pid(server_child_pid(sup, "on"))
      assert server_child_pid(sup, "off") == nil
      assert server_child_pid(sup, "bare") == nil
    end
  end

  # Servers run in the home's one engine. A tree runs them only when its
  # start says so (`:serve?`), and the answer is the tree's own.
  describe "a tree that does not serve" do
    @none %{started: [], stopped: [], unchanged: [], failed: []}

    # A start that leaves the option out must not turn the daemon's work on.
    test "is what a supervisor started without :serve? is", %{
      cap_registry: cap_registry,
      suffix: suffix
    } do
      server = %{name: "alpha", discoverer: HappyDiscoverer, caller: StubCaller}

      opts = [
        capability_registry: cap_registry,
        mcp_registry: :"mcp_sup_untold_reg_#{suffix}"
      ]

      sup =
        start_supervised!(
          {McpSupervisor, [name: :"mcp_sup_untold_#{suffix}", servers: [server]] ++ opts},
          id: :mcp_supervisor_untold_test
        )

      assert server_child_pid(sup, "alpha") == nil
      assert McpSupervisor.reload(sup, [{:servers, [server]} | opts]) == {:ok, @none}

      assert McpSupervisor.restart_server(sup, {:operator, "alpha"}, [{:servers, [server]} | opts]) ==
               {:error, :not_serving}

      assert server_child_pid(sup, "alpha") == nil
    end

    # A caller's options name the registry a started server publishes in,
    # which another tree may own: they never say whether this tree serves.
    test "starts none whichever registry a caller's options name", %{
      cap_registry: cap_registry,
      suffix: suffix
    } do
      server = %{name: "alpha", discoverer: HappyDiscoverer, caller: StubCaller}
      serving_registry = :"mcp_sup_serving_reg_#{suffix}"

      start_supervised!(
        {McpSupervisor,
         [
           name: :"mcp_sup_serving_#{suffix}",
           mcp_registry: serving_registry,
           capability_registry: cap_registry,
           serve?: true,
           servers: []
         ]},
        id: :mcp_supervisor_serving_test
      )

      sup =
        start_supervised!(
          {McpSupervisor,
           [
             name: :"mcp_sup_not_serving_#{suffix}",
             mcp_registry: :"mcp_sup_not_serving_reg_#{suffix}",
             capability_registry: cap_registry,
             serve?: false
           ]},
          id: :mcp_supervisor_not_serving_test
        )

      opts = [capability_registry: cap_registry, mcp_registry: serving_registry]

      assert McpSupervisor.reload(sup, [{:servers, [server]} | opts]) == {:ok, @none}

      assert McpSupervisor.restart_server(sup, {:operator, "alpha"}, [{:servers, [server]} | opts]) ==
               {:error, :not_serving}

      assert server_child_pid(sup, "alpha") == nil

      assert McpSupervisor.serving?(serving_registry)
      refute McpSupervisor.serving?(:"mcp_sup_not_serving_reg_#{suffix}")
      refute McpSupervisor.serving?(:"mcp_sup_no_reg_#{suffix}")
    end
  end

  # A start takes its spec from the configuration as it stands when it is its
  # turn, never from its caller: what a caller read may have been changed, or
  # turned off, since.
  describe "restart_server/3 and the configuration" do
    setup %{cap_registry: cap_registry, suffix: suffix} do
      previous = Application.get_env(:fermix_core, :mcp_servers)
      on_exit(fn -> Application.put_env(:fermix_core, :mcp_servers, previous || []) end)
      Application.put_env(:fermix_core, :mcp_servers, [])

      opts = [mcp_registry: :"mcp_sup_turn_reg_#{suffix}", capability_registry: cap_registry]

      sup =
        start_supervised!(
          {McpSupervisor, [name: :"mcp_sup_turn_#{suffix}", serve?: true, servers: []] ++ opts},
          id: :mcp_supervisor_turn_test
        )

      server = %{
        name: "alpha",
        transport: :stdio,
        command: "fake-server",
        enabled?: true,
        discoverer: HappyDiscoverer,
        caller: StubCaller,
        reporter: self(),
        tools_overrides: %{},
        env_secrets: []
      }

      %{sup: sup, server: server, opts: opts ++ [anubis_starter: RecordingAnubisStarter]}
    end

    test "starts what is configured now", %{sup: sup, server: server, opts: opts} do
      Application.put_env(:fermix_core, :mcp_servers, [%{server | command: "changed-server"}])

      assert {:ok, pid} = McpSupervisor.restart_server(sup, {:operator, "alpha"}, opts)
      assert server_child_pid(sup, "alpha") == pid
      assert_receive {:anubis_starter_invoked, %{command: "changed-server"}}
    end

    test "starts nothing that is turned off or gone", %{sup: sup, server: server, opts: opts} do
      Application.put_env(:fermix_core, :mcp_servers, [%{server | enabled?: false}])

      for name <- ["alpha", "never_there"] do
        assert McpSupervisor.restart_server(sup, {:operator, name}, opts) ==
                 {:error, :not_desired}
      end

      assert McpSupervisor.restart_server(sup, {:plugin, "never_there"}, opts) ==
               {:error, :not_desired}

      assert server_child_pid(sup, "alpha") == nil
    end

    # The owner turns a server off while a check starts it: the reload waits
    # for the start and then stops it. Side by side, the reload would find
    # nothing to stop and the start would leave a turned-off server running.
    test "a reload waits for a start under way, and stops it", %{
      sup: sup,
      server: server,
      opts: opts
    } do
      Application.put_env(:fermix_core, :mcp_servers, [server])
      held = Keyword.put(opts, :anubis_starter, HeldStarter)

      start = Task.async(fn -> McpSupervisor.restart_server(sup, {:operator, "alpha"}, held) end)
      assert_receive {:held, holder}, 10_000

      Application.put_env(:fermix_core, :mcp_servers, [%{server | enabled?: false}])
      reload = Task.async(fn -> McpSupervisor.reload(sup, opts) end)
      assert Task.yield(reload, 300) == nil

      send(holder, :go_on)
      assert {:ok, _pid} = Task.await(start, 30_000)
      assert {:ok, %{stopped: ["alpha"], started: []}} = Task.await(reload, 30_000)
      assert server_child_pid(sup, "alpha") == nil
    end
  end

  test "skips Anubis starter for servers without command (test/discoverer-only path)", %{
    cap_registry: cap_registry,
    suffix: suffix
  } do
    {:ok, _} =
      start_supervised(
        {McpSupervisor,
         [
           name: :"mcp_sup_no_anubis_#{suffix}",
           serve?: true,
           mcp_registry: :"mcp_sup_no_anubis_reg_#{suffix}",
           capability_registry: cap_registry,
           anubis_starter: RecordingAnubisStarter,
           servers: [
             %{
               name: "github",
               discoverer: HappyDiscoverer,
               caller: StubCaller,
               reporter: self()
             }
           ]
         ]},
        id: :mcp_supervisor_no_anubis_test
      )

    refute_receive {:anubis_starter_invoked, _server}, 100
    refute_receive {:fake_anubis_started, _opts}, 100
  end

  describe "source-qualified identity" do
    test "a plugin server and an operator server of the same name are distinct children", %{
      cap_registry: cap_registry,
      suffix: suffix
    } do
      sup =
        start_supervised!(
          {McpSupervisor,
           [
             name: :"mcp_sup_source_#{suffix}",
             serve?: true,
             mcp_registry: :"mcp_sup_source_reg_#{suffix}",
             capability_registry: cap_registry,
             servers: [
               %{name: "acme", discoverer: HappyDiscoverer, caller: StubCaller},
               %{
                 source_id: {:plugin, "acme"},
                 name: "acme",
                 discoverer: HappyDiscoverer,
                 caller: StubCaller
               }
             ]
           ]},
          id: :mcp_supervisor_source_test
        )

      operator = server_child_pid(sup, :operator, "acme")
      plugin = server_child_pid(sup, :plugin, "acme")

      assert is_pid(operator)
      assert is_pid(plugin)
      refute operator == plugin
    end

    test "stopping the plugin source leaves the operator server of the same name running", %{
      cap_registry: cap_registry,
      suffix: suffix
    } do
      sup =
        start_supervised!(
          {McpSupervisor,
           [
             name: :"mcp_sup_stop_#{suffix}",
             serve?: true,
             mcp_registry: :"mcp_sup_stop_reg_#{suffix}",
             capability_registry: cap_registry,
             servers: [
               %{name: "acme", discoverer: HappyDiscoverer, caller: StubCaller},
               %{
                 source_id: {:plugin, "acme"},
                 name: "acme",
                 discoverer: HappyDiscoverer,
                 caller: StubCaller
               }
             ]
           ]},
          id: :mcp_supervisor_stop_test
        )

      plugin = server_child_pid(sup, :plugin, "acme")

      assert :ok = McpSupervisor.stop_server(sup, {:plugin, "acme"})

      refute Process.alive?(plugin)
      assert server_child_pid(sup, :plugin, "acme") == nil
      assert is_pid(server_child_pid(sup, :operator, "acme"))
    end

    test "stopping a source that is not running is already proven", %{
      cap_registry: cap_registry,
      suffix: suffix
    } do
      sup =
        start_supervised!(
          {McpSupervisor,
           [
             name: :"mcp_sup_stop_absent_#{suffix}",
             serve?: true,
             mcp_registry: :"mcp_sup_stop_absent_reg_#{suffix}",
             capability_registry: cap_registry,
             servers: []
           ]},
          id: :mcp_supervisor_stop_absent_test
        )

      assert :ok = McpSupervisor.stop_server(sup, {:plugin, "acme"})
    end

    test "restart_server proves the old child died before starting the new one", %{
      cap_registry: cap_registry,
      suffix: suffix
    } do
      reg_name = :"mcp_sup_restart_reg_#{suffix}"
      spec = %{source_id: {:plugin, "acme"}, name: "acme", discoverer: HappyDiscoverer}

      sup =
        start_supervised!(
          {McpSupervisor,
           [
             name: :"mcp_sup_restart_#{suffix}",
             serve?: true,
             mcp_registry: reg_name,
             capability_registry: cap_registry,
             servers: [spec]
           ]},
          id: :mcp_supervisor_restart_test
        )

      old = server_child_pid(sup, :plugin, "acme")

      assert {:ok, new} =
               McpSupervisor.restart_server(sup, {:plugin, "acme"},
                 servers: [spec],
                 capability_registry: cap_registry,
                 mcp_registry: reg_name
               )

      refute Process.alive?(old)
      assert is_pid(new)
      assert server_child_pid(sup, :plugin, "acme") == new
    end

    # The safety property credential rotation depends on: a stop that cannot
    # prove death must not report success, or the caller commits a new PAT
    # while the old in-memory bearer is still alive.
    test "a stop that cannot prove death returns an error" do
      wedged = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> if Process.alive?(wedged), do: Process.exit(wedged, :kill) end)

      {:ok, fake} = WedgedSupervisor.start_link(wedged)

      assert {:error, {:stop_not_proven, {:plugin, "acme"}}} =
               McpSupervisor.stop_server(fake, {:plugin, "acme"})
    end
  end

  describe "remote specs" do
    test "a remote spec that declares process env is refused", %{
      cap_registry: cap_registry,
      suffix: suffix
    } do
      assert_raise ArgumentError, ~r/must not declare/, fn ->
        McpSupervisor.init(
          name: :"mcp_sup_remote_env_#{suffix}",
          serve?: true,
          mcp_registry: :"mcp_sup_remote_env_reg_#{suffix}",
          capability_registry: cap_registry,
          servers: [
            %{
              source_id: {:plugin, "acme"},
              name: "acme",
              transport: :streamable_http,
              env: %{"ACME_TOKEN" => "leak"}
            }
          ]
        )
      end
    end

    test "connect → initialize → discover → ready, with no subprocess", %{
      cap_registry: cap_registry,
      suffix: suffix
    } do
      status = start_supervised!({RuntimeStatus, name: :"mcp_sup_rs_#{suffix}"})
      agent = RemoteFixture.start_agent()

      sup =
        start_supervised!(
          {McpSupervisor,
           [
             name: :"mcp_sup_remote_#{suffix}",
             serve?: true,
             mcp_registry: :"mcp_sup_remote_reg_#{suffix}",
             capability_registry: cap_registry,
             runtime_status: status,
             anubis_starter: RemoteFixture.Starter,
             servers: [RemoteFixture.spec(agent)]
           ]},
          id: :mcp_supervisor_remote_test
        )

      assert eventually(fn ->
               match?({:ok, %{status: :ready}}, RuntimeStatus.fetch(status, {:plugin, "acme"}))
             end)

      # Two signed tools become two capabilities under their EXACT upstream
      # names — `name_mode: :preserve` never produces `acme_acme_*` (§7.7).
      assert Enum.sort(cap_names(cap_registry)) == ["acme_get_note", "acme_search"]
      assert is_pid(server_child_pid(sup, :plugin, "acme"))
    end

    test "an owner that refuses leaves a visible terminal status", %{
      cap_registry: cap_registry,
      suffix: suffix
    } do
      status = start_supervised!({RuntimeStatus, name: :"mcp_sup_rs_bad_#{suffix}"})
      agent = RemoteFixture.start_agent(:unauthorized)

      start_supervised!(
        {McpSupervisor,
         [
           name: :"mcp_sup_remote_bad_#{suffix}",
           serve?: true,
           mcp_registry: :"mcp_sup_remote_bad_reg_#{suffix}",
           capability_registry: cap_registry,
           runtime_status: status,
           anubis_starter: RemoteFixture.Starter,
           servers: [RemoteFixture.spec(agent)]
         ]},
        id: :mcp_supervisor_remote_bad_test
      )

      assert eventually(fn ->
               match?(
                 {:ok, %{status: :reauthorization_required}},
                 RuntimeStatus.fetch(status, {:plugin, "acme"})
               )
             end)

      assert cap_names(cap_registry) == []
    end
  end

  defp cap_names(cap_registry) do
    cap_registry
    |> CapabilityRegistry.list(kind: :mcp)
    |> Enum.map(& &1.name)
  end

  defp server_child_pid(sup, name), do: server_child_pid(sup, :operator, name)

  defp registration_pid(subtree, name) do
    child = {:mcp_server, name}

    subtree
    |> Supervisor.which_children()
    |> Enum.find_value(fn
      {^child, pid, _type, _modules} when is_pid(pid) -> pid
      _other -> nil
    end)
  end

  defp hidden?(cap_registry, name) do
    case CapabilityRegistry.find(cap_registry, name) do
      {:ok, capability} -> capability.hidden_from_agent?
      :error -> false
    end
  end

  defp server_child_pid(sup, kind, name) do
    source_id = {kind, name}

    sup
    |> Supervisor.which_children()
    |> Enum.find_value(fn
      {{:mcp_server_supervisor, ^source_id, _hash}, pid, _type, _modules} -> pid
      _other -> nil
    end)
  end

  defp eventually(fun, deadline_ms \\ 500) do
    deadline = System.monotonic_time(:millisecond) + deadline_ms
    poll(fun, deadline)
  end

  defp poll(fun, deadline) do
    if fun.() do
      true
    else
      if System.monotonic_time(:millisecond) >= deadline do
        false
      else
        Process.sleep(20)
        poll(fun, deadline)
      end
    end
  end

  defp restore_sandbox(nil), do: Application.delete_env(:fermix_core, :sandbox)
  defp restore_sandbox(value), do: Application.put_env(:fermix_core, :sandbox, value)

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)
end
