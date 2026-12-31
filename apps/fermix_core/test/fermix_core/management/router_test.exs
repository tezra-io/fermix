defmodule FermixCore.Management.RouterTest do
  use ExUnit.Case, async: true

  alias FermixCore.BuildInfo
  alias FermixCore.Computers.Computer
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Management.Detect
  alias FermixCore.Management.Doctor
  alias FermixCore.Management.Jobs
  alias FermixCore.Management.Lifecycle
  alias FermixCore.Management.McpServers.DraftValues
  alias FermixCore.Management.Placement
  alias FermixCore.Management.Protocol
  alias FermixCore.Management.Router

  @identity %{
    "engine_id" => "fermix-engine-test",
    "product_version" => "1.2.3",
    "build_id" => "build-456",
    "source_commit" => "abcdef123456",
    "distribution_identity" => "macos_app",
    "artifact_target" => "macos_aarch64",
    "architecture" => "arm64",
    "pid" => "4321"
  }

  test "hello returns protocol, capability, engine, and setup endpoint identity" do
    request = request("hello")

    assert {:ok, result} =
             Router.route(request,
               identity_provider: fn -> {:ok, @identity} end,
               endpoint_opts: [port: 4041]
             )

    assert result == %{
             "protocol" => %{
               "current_version" => 2,
               "minimum_version" => 1,
               "maximum_version" => 2
             },
             "capabilities" => %{
               "methods" => Protocol.methods(),
               "minimum_versions" => Protocol.method_minimum_versions()
             },
             "engine" => @identity,
             "setup" => %{
               "origin" => "http://127.0.0.1:4041",
               "path" => "/setup"
             }
           }
  end

  test "hello defaults to the shared immutable build identity" do
    assert {:ok, result} =
             Router.route(request("hello"), endpoint_opts: [port: 4030])

    expected_engine =
      BuildInfo.public_identity()
      |> Map.put("pid", System.pid())

    assert result["engine"] == expected_engine
  end

  test "hello rejects non-public engine identity values" do
    invalid_identity = Map.put(@identity, "pid", self())

    assert {:error, :unavailable, %{"capability" => "engine_identity"}} =
             Router.route(request("hello"),
               identity_provider: fn -> {:ok, invalid_identity} end,
               endpoint_opts: [port: 4030]
             )
  end

  test "hello reports dependency failures without exposing internal reasons" do
    secret_reason = {:bad_identity, "authorization-token"}

    assert {:error, :unavailable, %{"capability" => "engine_identity"}} =
             Router.route(request("hello"),
               identity_provider: fn -> {:error, secret_reason} end,
               endpoint_opts: [port: 4030]
             )
  end

  test "overview.get returns a stable projection without internal paths or errors" do
    health = %{
      status: :ready,
      restart_required?: false,
      providers: [
        %{name: "openai_codex", status: :ready, auth_mode: :oauth, primary: true}
      ],
      failures: [%{component: "channel:telegram", reason: {:secret, "/Users/private"}}]
    }

    snapshot = %{
      generated_at: ~U[2026-08-19 10:30:00Z],
      readiness: %{status: :ready, failures: health.failures},
      daemon: %{status: :running, version: "1.2.3", uptime_ms: 5_000, pid: "4321"},
      provider: %{
        active: :openai_codex,
        model: "gpt-5.6-sol",
        auth_mode: :oauth,
        reasoning_effort: :high
      },
      channels: [
        %{
          name: "telegram",
          status: :ready,
          enabled: true,
          mode: :polling,
          process_alive: true
        }
      ],
      memory: %{
        database_path: "/Users/private/.fermix/memory.db",
        repo: :ready,
        conversation_store: :ready,
        store: :ready,
        paths: %{skills: "/Users/private/.fermix/workspace/skills"}
      },
      jobs: %{
        scheduled: 1,
        running: 0,
        paused: 0,
        failed_recent: 1,
        next: nil,
        status: :unavailable,
        error: "{:secret, \"authorization-token\"}"
      },
      agents: %{
        main: %{
          health: :online,
          activity: :idle,
          status: :idle,
          active_conversations: 0,
          pending_conversations: 0
        },
        skill_workers: 1,
        running_skill_workers: 0
      },
      realtime: %{
        enabled: true,
        status: :ready,
        provider: :openai,
        engine: "openai_live",
        model: "gpt-realtime",
        socket_path: "/Users/private/.fermix/realtime.sock",
        socket_alive: true,
        active_sessions: 0,
        active_clients: 1,
        companion_connected?: true
      },
      capabilities: %{builtin: 3, skill: 2, mcp: 1, total: 6},
      paths: %{
        home: "/Users/private/.fermix",
        config: "/Users/private/.fermix/config.toml",
        logs: "/Users/private/.fermix/logs",
        traces: "/Users/private/.fermix/traces"
      }
    }

    assert {:ok, result} =
             Router.route(request("overview.get"),
               health_reporter: fn -> health end,
               overview_provider: fn ^health -> {:ok, snapshot} end
             )

    assert result["generated_at"] == "2026-08-19T10:30:00Z"
    assert result["readiness"] == %{"status" => "ready", "failure_count" => 1}

    assert result["health"]["providers"] == [
             %{
               "name" => "openai_codex",
               "status" => "ready",
               "auth_mode" => "oauth",
               "primary" => true
             }
           ]

    assert result["memory"] == %{
             "repo" => "ready",
             "conversation_store" => "ready",
             "store" => "ready"
           }

    assert result["jobs"] == %{
             "scheduled" => 1,
             "running" => 0,
             "paused" => 0,
             "failed_recent" => 1,
             "next" => nil,
             "status" => "unavailable"
           }

    assert result["realtime"]["socket_alive"] == true
    assert result["realtime"]["engine"] == "openai_live"
    refute Map.has_key?(result["realtime"], "socket_path")

    encoded = Jason.encode!(result)
    refute encoded =~ "/Users/private"
    refute encoded =~ "authorization-token"
    refute encoded =~ "database_path"
    refute encoded =~ "paths"
    refute encoded =~ "\"reason\":"
    refute encoded =~ "\"error\":"
  end

  test "overview.get maps provider failures to an allowlisted public error" do
    assert {:error, :unavailable, %{"capability" => "overview"}} =
             Router.route(request("overview.get"),
               health_reporter: fn -> %{status: :ready, providers: [], failures: []} end,
               overview_provider: fn _health -> {:error, {:secret, "authorization-token"}} end
             )
  end

  test "setup.session.create returns only the one-use URL and expiration metadata" do
    parent = self()

    assert {:ok, result} =
             Router.route(request("setup.session.create"),
               endpoint_opts: [port: 4041],
               launch_token_provider: fn ->
                 send(parent, :minted)
                 {:ok, %{token: "one/use token", expires_at_ms: 1_800_000}}
               end
             )

    assert_received :minted

    assert result == %{
             "url" => "http://127.0.0.1:4041/setup?t=one%2Fuse+token",
             "expires_at_ms" => 1_800_000
           }

    refute Map.has_key?(result, "token")
    refute Map.has_key?(result, "fingerprint")
    refute Map.has_key?(result, "path")
  end

  test "setup.session.create resolves the endpoint before minting a token" do
    parent = self()

    assert {:error, :unavailable, %{"capability" => "setup_session"}} =
             Router.route(request("setup.session.create"),
               endpoint_opts: [port: 70_000],
               launch_token_provider: fn -> send(parent, :minted) end
             )

    refute_received :minted
  end

  test "input-free methods refuse any params" do
    for method <- ~w(hello overview.get setup.session.create lifecycle.prepare diagnostics.build) do
      request = request(method, %{"unexpected" => true})

      assert {:error, :invalid_params, %{"method" => ^method}} = Router.route(request)
    end
  end

  test "every method carrying params refuses an unknown key" do
    for method <- ~w(doctor.start doctor.get doctor.cancel lifecycle.commit lifecycle.cancel) do
      request = request(method, %{"unexpected" => true})

      assert {:error, :invalid_params, %{"field" => "unexpected"}} = Router.route(request)
    end

    assert {:error, :invalid_params, %{"method" => "logs.query"}} =
             Router.route(request("logs.query", %{"unexpected" => true}))
  end

  test "unknown methods return a stable method_not_found result" do
    assert {:error, :method_not_found, %{"method" => "missing.method"}} =
             Router.route(request("missing.method"))
  end

  # The two refusals must stay distinguishable: one says restart onto a newer
  # engine, the other says no such method exists anywhere. A shared shape would
  # send an operator chasing an upgrade that changes nothing.
  test "a v2 method on a v1 session is refused with the version it requires" do
    assert {:error, :method_not_found, %{"method" => "setup.state.get", "requires" => 2}} =
             Router.route(request("setup.state.get"))

    refute match?(%{"requires" => _requires}, elem(Router.route(request("missing.method")), 2))
  end

  # One loop over the published table, not a hand-kept list per describe block:
  # the two that stood here between them named twenty of the forty-two methods
  # and no plugin verb at all, so a method published above v1 and served at v1
  # was refused by nothing. The `requires` value is the table's own, so a method
  # introduced at any future version joins this gate by existing.
  test "every method the table publishes above v1 is refused on a v1 session" do
    above_v1 = Enum.reject(Protocol.method_minimum_versions(), fn {_method, min} -> min == 1 end)

    # A walk over an empty list proves nothing, and the family neither hand-kept
    # list named at all was the plugin verbs.
    assert above_v1 != []
    assert Enum.any?(above_v1, fn {method, _min} -> String.starts_with?(method, "plugins.") end)

    for {method, minimum} <- above_v1 do
      assert {:error, :method_not_found, %{"method" => ^method, "requires" => ^minimum}} =
               Router.route(request(method, %{})),
             "#{method} was served on a v1 session"
    end
  end

  test "a v2 method on a v2 session is served" do
    request = %{request("setup.state.get") | protocol_version: 2}

    assert {:ok, %{"readiness" => _readiness}} =
             Router.route(request, setup_state_reporter: fn _opts -> %{"readiness" => %{}} end)
  end

  describe "management operations" do
    setup context do
      lifecycle =
        start_supervised!(
          {Lifecycle,
           name: :"router_lifecycle_#{:erlang.phash2(context.test)}", shutdown: fn -> :ok end}
        )

      tasks = :"router_tasks_#{:erlang.phash2(context.test)}"
      start_supervised!({Task.Supervisor, name: tasks}, id: tasks)

      doctor =
        start_supervised!(
          {Doctor, name: :"router_doctor_#{:erlang.phash2(context.test)}", task_supervisor: tasks}
        )

      %{opts: [lifecycle_server: lifecycle, doctor_server: doctor]}
    end

    test "lifecycle prepare, commit, and cancel round-trip through public shapes", %{opts: opts} do
      assert {:ok, %{"lease_id" => lease_id, "ttl_ms" => ttl_ms} = prepared} =
               Router.route(request("lifecycle.prepare"), opts)

      assert is_binary(lease_id)
      assert is_integer(ttl_ms) and ttl_ms > 0
      refute Map.has_key?(prepared, "expires_at_ms")

      assert {:error, :busy, %{"operation" => "lifecycle"}} =
               Router.route(request("lifecycle.prepare"), opts)

      assert {:ok, %{"lease_id" => ^lease_id, "status" => "cancelled"}} =
               Router.route(request("lifecycle.cancel", %{"lease_id" => lease_id}), opts)

      assert {:error, :unknown_lease, %{"lease_id" => ^lease_id}} =
               Router.route(request("lifecycle.commit", %{"lease_id" => lease_id}), opts)

      assert {:error, :invalid_params, %{"field" => "lease_id"}} =
               Router.route(request("lifecycle.commit", %{"lease_id" => 42}), opts)
    end

    test "doctor start, get, and cancel round-trip through public shapes", %{opts: opts} do
      descriptors = [
        %{
          id: "readiness",
          category: :runtime,
          severity: :critical,
          applicability: :always,
          origin: :engine,
          run: fn -> %{name: "readiness", status: :ok, detail: "ready"} end
        }
      ]

      opts = Keyword.put(opts, :descriptors, descriptors)

      assert {:ok, %{"session_id" => session_id, "scope" => "local"}} =
               Router.route(request("doctor.start"), opts)

      assert {:ok, %{"session_id" => ^session_id}} =
               Router.route(request("doctor.get", %{"session_id" => session_id}), opts)

      assert {:ok, %{"status" => status}} =
               Router.route(request("doctor.cancel", %{"session_id" => session_id}), opts)

      assert status in ~w(completed cancelled)

      assert {:error, :unknown_session, %{"session_id" => "doctor:missing"}} =
               Router.route(request("doctor.get", %{"session_id" => "doctor:missing"}), opts)

      assert {:error, :invalid_params, %{"field" => "scope"}} =
               Router.route(request("doctor.start", %{"scope" => "everything"}), opts)
    end

    test "logs.query params and bounded errors cross the boundary intact", %{opts: opts} do
      parent = self()

      query = fn params, _query_opts ->
        send(parent, {:query, params})
        {:ok, %{"entries" => [], "count" => 0, "truncated" => false, "cursor" => nil}}
      end

      opts = Keyword.put(opts, :logs_query, query)

      assert {:ok, %{"count" => 0}} =
               Router.route(request("logs.query", %{"limit" => 10, "level" => "info"}), opts)

      assert_receive {:query, %{"limit" => 10, "level" => "info"}}

      expired = Keyword.put(opts, :logs_query, fn _params, _opts -> {:error, :cursor_expired} end)

      assert {:error, :cursor_expired, %{"method" => "logs.query"}} =
               Router.route(request("logs.query", %{"cursor" => "stale"}), expired)
    end

    test "diagnostics.build returns the builder's object and hides its failures", %{opts: opts} do
      report = %{"schema_version" => 1, "engine" => %{}}
      built = Keyword.put(opts, :diagnostics_builder, fn _opts -> {:ok, report} end)

      assert {:ok, ^report} = Router.route(request("diagnostics.build"), built)

      failing =
        Keyword.put(opts, :diagnostics_builder, fn _opts ->
          {:error, {:secret_reason, "authorization-token"}}
        end)

      assert {:error, :unavailable, %{"capability" => "diagnostics"}} =
               Router.route(request("diagnostics.build"), failing)
    end
  end

  # Every settings and secret refusal becomes a public error in one place, so
  # the two write families answer the same code for the same cause. The seams
  # inject the writer, never a rendered envelope: what is under test here is the
  # translation from an in-VM refusal to a wire code.
  describe "settings and secret operations" do
    test "the section inventory is published as the daemon orders it" do
      inventory = fn -> [%{id: "memory", pane: "memory", title: "Memory"}] end

      assert {:ok, %{"sections" => [section]}} =
               Router.route(v2("settings.sections"), settings_sections: inventory)

      assert section == %{"id" => "memory", "pane" => "memory", "title" => "Memory"}
    end

    # A server on an older protocol than this computer's answers
    # daemon_too_old until its update takes this one: the computer still
    # lists its own sections, and says the server is behind, as home.status
    # and job.list do.
    test "on a linked computer whose server is behind, settings.sections lists its own" do
      inventory = fn ->
        [
          %{id: "sandbox", pane: "safety", title: "Sandbox"},
          %{id: "routing", pane: "agent", title: "Routing"}
        ]
      end

      behind = fn _request, _opts -> {:error, :daemon_too_old, %{"maximum_version" => 1}} end

      assert {:ok, %{"sections" => sections, "primary_missing" => missing}} =
               Router.route(v2("settings.sections"),
                 settings_sections: inventory,
                 computer?: true,
                 macos?: true,
                 primary_forward: behind
               )

      assert Enum.map(sections, & &1["id"]) == ["computer.sandbox"]

      assert missing ==
               "The server runs an older Fermix than this computer. It updates on its own " <>
                 "once the app for each computer that keeps your backups carries the newer one."
    end

    test "a section read serves the view, and an unknown section is invalid_params" do
      view = fn "memory", _opts ->
        {:ok, %{"id" => "memory", "title" => "Memory", "rows" => []}}
      end

      assert {:ok, %{"id" => "memory"}} =
               Router.route(v2("settings.get", %{"section" => "memory"}), settings_reader: view)

      unknown = fn section, _opts -> {:error, {:unknown_section, section}} end

      assert {:error, :invalid_params, %{"field" => "section"}} =
               Router.route(v2("settings.get", %{"section" => "nope"}), settings_reader: unknown)
    end

    test "a read with no section named is refused rather than answered" do
      assert {:error, :invalid_params, %{"field" => "section"}} =
               Router.route(v2("settings.get", %{}))

      assert {:error, :invalid_params, %{"field" => "extra"}} =
               Router.route(v2("settings.get", %{"section" => "memory", "extra" => 1}))
    end

    test "an apply carries its values through and answers with what landed" do
      writer = fn "memory", %{"review_interval_hours" => 6}, _opts ->
        {:ok, %{"applied" => ["review_interval_hours"]}}
      end

      params = %{"section" => "memory", "values" => %{"review_interval_hours" => 6}}

      assert {:ok, %{"applied" => ["review_interval_hours"]}} =
               Router.route(v2("settings.apply", params), settings_writer: writer)
    end

    test "an apply with no values object is refused by field" do
      assert {:error, :invalid_params, %{"field" => "values"}} =
               Router.route(v2("settings.apply", %{"section" => "memory"}))
    end

    test "a refused value answers invalid_params with the daemon's own sentence" do
      writer = fn _section, _values, _opts ->
        {:error, {:invalid_params, "sandbox_mode", "invalid sandbox mode."}}
      end

      params = %{"section" => "sandbox", "values" => %{"sandbox_mode" => "paranoid"}}

      assert {:error, :invalid_params, details} =
               Router.route(v2("settings.apply", params), settings_writer: writer)

      assert details == %{"field" => "sandbox_mode", "sentence" => "invalid sandbox mode."}
    end

    test "an outside edit and an unreadable file are two codes, not one" do
      changed = fn _section, _values, _opts -> {:error, {:external_change, ["sandbox"]}} end
      unreadable = fn _section, _values, _opts -> {:error, {:config_unreadable, "line 14."}} end
      params = %{"section" => "sandbox", "values" => %{}}

      assert {:error, :external_change, %{"section" => "sandbox"}} =
               Router.route(v2("settings.apply", params), settings_writer: changed)

      assert {:error, :config_unreadable, %{"sentence" => "line 14."}} =
               Router.route(v2("settings.apply", params), settings_writer: unreadable)
    end

    # M97 §19.5: a change to the server's sandbox or coding approval sent by
    # one of its computers is recorded once it stood, and only where a value
    # moved, so a write that changed nothing never displaces what was told.
    test "a change from a computer is recorded for each of the server's limits it moved" do
      test = self()

      before = %{
        "sandbox_mode" => "open",
        "sandbox_profile" => "bare",
        "harness_approved" => false
      }

      reader = fn
        "sandbox", _opts ->
          {:ok,
           %{
             "id" => "sandbox",
             "title" => "Sandbox",
             "rows" => [
               %{"key" => "sandbox_mode", "value" => before["sandbox_mode"]},
               %{"key" => "sandbox_profile", "value" => before["sandbox_profile"]},
               %{"key" => "sandbox_env_allow", "value" => ["GARDEN_TOKEN"]}
             ]
           }}

        "harness_machine", _opts ->
          {:ok,
           %{
             "id" => "harness_machine",
             "title" => "This server",
             "rows" => [%{"key" => "harness_approved", "value" => before["harness_approved"]}]
           }}
      end

      opts = [
        actor: {:desktop, "dev-1"},
        settings_reader: reader,
        settings_writer: fn _section, values, _opts -> {:ok, %{"applied" => Map.keys(values)}} end,
        record_change: fn _home, change -> send(test, {:said, change}) && :ok end,
        computer_lookup: fn "dev-1" ->
          {:ok, %Computer{device_id: "dev-1", name: "loft Linux"}}
        end
      ]

      apply = fn section, values, opts ->
        Router.route(v2("settings.apply", %{"section" => section, "values" => values}), opts)
      end

      # Nothing moved: nothing is said.
      assert {:ok, _applied} = apply.("sandbox", %{"sandbox_mode" => "open"}, opts)
      assert {:ok, _applied} = apply.("harness_machine", %{"harness_approved" => false}, opts)
      refute_received {:said, _change}

      assert {:ok, _applied} =
               apply.(
                 "sandbox",
                 %{
                   "sandbox_mode" => "open",
                   "sandbox_profile" => "extended",
                   "sandbox_env_allow" => ["GARDEN_TOKEN", "LEDGER_TOKEN"]
                 },
                 opts
               )

      assert_received {:said,
                       %{what: :sandbox_profile, value: "extended", computer: "loft Linux"}}

      assert_received {:said,
                       %{
                         what: :sandbox_env_allow,
                         value: ["GARDEN_TOKEN", "LEDGER_TOKEN"],
                         computer: "loft Linux"
                       }}

      refute_received {:said, _change}

      assert {:ok, _applied} = apply.("harness_machine", %{"harness_approved" => true}, opts)
      assert_received {:said, %{what: :harness_approved, value: true}}

      # The owner's own socket, and a write that did not stand, say nothing.
      assert {:ok, _applied} =
               apply.("sandbox", %{"sandbox_mode" => "strict"}, Keyword.delete(opts, :actor))

      refused = Keyword.put(opts, :settings_writer, fn _s, _v, _o -> {:error, {:busy, "x"}} end)
      assert {:error, :busy, _details} = apply.("sandbox", %{"sandbox_mode" => "strict"}, refused)
      refute_received {:said, _change}
    end

    # M97 §19.3: `computer` is published as itself, and no other id names it.
    test "this computer's own section answers only under the id it is published as" do
      opts = [computer?: true, macos?: true]

      for method <- ~w(settings.get settings.apply) do
        params = %{"section" => "computer.computer", "values" => %{"computer_enabled" => true}}
        params = if method == "settings.get", do: Map.delete(params, "values"), else: params

        assert {:error, :invalid_params, %{"field" => "section"}} =
                 Router.route(v2(method, params), opts),
               method
      end
    end

    # The owner's decision: StackChan is not part of Always On, so a linked
    # Mac publishes no StackChan of its own and refuses a write to it, in the
    # StackChan screens' words, before anything is written.
    test "this Mac's StackChan is refused while the home is on a server, saying why" do
      nothing = fn _section, _values, _opts -> flunk("StackChan's switch was written") end
      unread = fn _section, _opts -> flunk("StackChan's section was read") end
      opts = [computer?: true, macos?: true, settings_writer: nothing, settings_reader: unread]
      values = %{"accessories_enabled" => true}

      for {method, params} <- [
            {"settings.apply", %{"section" => "computer.accessories", "values" => values}},
            {"settings.get", %{"section" => "computer.accessories"}}
          ] do
        assert {:error, :invalid_params,
                %{
                  "field" => "section",
                  "sentence" => "StackChan works only while Fermix runs on this Mac."
                }} = Router.route(v2(method, params), opts),
               method
      end
    end

    # The refusal of a sandbox value of this computer's own names this
    # computer's sandbox, so the reload a surface sends is answered here.
    test "an outside edit refusing this computer's sandbox value names this computer's section" do
      changed = fn "env:LEDGER_TOKEN", _value -> {:error, {:external_change, ["sandbox"]}} end
      params = %{"id" => "computer.env:LEDGER_TOKEN", "value" => "ledger-7c41"}

      assert {:error, :external_change, %{"section" => "computer.sandbox"}} =
               Router.route(v2("secret.set", params),
                 computer?: true,
                 macos?: true,
                 secret_writer: changed
               )
    end

    test "a reload answers the state it left behind" do
      reloader = fn _opts -> {:ok, %{"reloaded" => true, "config_state" => "clear"}} end

      assert {:ok, %{"reloaded" => true, "config_state" => "clear"}} =
               Router.route(v2("settings.reload"), settings_reloader: reloader)
    end

    test "a secret is stored by id and answered with presence alone" do
      writer = fn "openai_api_key", "sk-live" ->
        {:ok, %{"id" => "openai_api_key", "present" => true}}
      end

      params = %{"id" => "openai_api_key", "value" => "sk-live"}

      assert {:ok, %{"id" => "openai_api_key", "present" => true}} =
               Router.route(v2("secret.set", params), secret_writer: writer)
    end

    test "a keyring refusal is its own code, with the published reason word" do
      writer = fn _id, _value ->
        {:error, {:secret_store_failed, "openai_api_key", "locked"}}
      end

      params = %{"id" => "openai_api_key", "value" => "sk-live"}

      assert {:error, :secret_store_failed, details} =
               Router.route(v2("secret.set", params), secret_writer: writer)

      assert details == %{"id" => "openai_api_key", "reason" => "locked"}
    end

    test "a secret write with no value is refused before anything is stored" do
      assert {:error, :invalid_params, %{"field" => "value"}} =
               Router.route(v2("secret.set", %{"id" => "openai_api_key"}))
    end

    test "a secret is forgotten by id" do
      clearer = fn "openai_api_key" -> {:ok, %{"id" => "openai_api_key", "present" => false}} end

      assert {:ok, %{"present" => false}} =
               Router.route(v2("secret.clear", %{"id" => "openai_api_key"}),
                 secret_clearer: clearer
               )
    end
  end

  describe "job and flow operations" do
    setup context do
      tasks = :"router_tasks_#{:erlang.phash2(context.test)}"
      start_supervised!({Task.Supervisor, name: tasks}, id: tasks)

      server =
        start_supervised!(
          {Jobs, name: :"router_jobs_#{:erlang.phash2(context.test)}", task_supervisor: tasks}
        )

      %{operation_opts: [jobs: [server: server]]}
    end

    test "detection answers only the targets asked for", %{operation_opts: opts} do
      probes = [claude_code: fn -> true end]
      params = %{"targets" => ["claude_code"]}

      assert {:ok, %{"results" => [row]}} =
               Router.route(v2("setup.detect", params),
                 operation_opts: Keyword.put(opts, :probes, probes)
               )

      assert row == %{"target" => "claude_code", "present" => true, "detail" => nil}
    end

    # The ceiling is the catalog: a request may ask every target once, and a
    # longer list can only repeat one.
    test "detection takes as many targets as the catalog holds", %{operation_opts: opts} do
      opts = Keyword.put(opts, :probes, claude_code: fn -> true end)
      most = List.duplicate("claude_code", length(Detect.targets()))

      assert {:ok, %{"results" => rows}} =
               Router.route(v2("setup.detect", %{"targets" => most}), operation_opts: opts)

      assert length(rows) == length(most)

      assert {:error, :invalid_params, %{"field" => "targets"}} =
               Router.route(v2("setup.detect", %{"targets" => ["claude_code" | most]}),
                 operation_opts: opts
               )
    end

    test "a detection target this daemon has no probe for is refused by field" do
      assert {:error, :invalid_params, %{"field" => "targets"}} =
               Router.route(v2("setup.detect", %{"targets" => ["everything"]}))

      assert {:error, :invalid_params, %{"field" => "targets"}} =
               Router.route(v2("setup.detect", %{}))
    end

    test "a started job answers with the uniform view", %{operation_opts: opts} do
      probe = fn :anthropic, _probe_opts -> {:ok, %{model: "m", latency_ms: 1}} end
      params = %{"provider" => "anthropic"}

      assert {:ok, view} =
               Router.route(v2("providers.probe.start", params),
                 operation_opts: Keyword.put(opts, :probe, probe)
               )

      assert view["kind"] == "provider_probe"

      assert Enum.sort(Map.keys(view)) ==
               ~w(budget_ms failure finished_at job_id kind phase progress result started_at
                  status target)

      # An engine with no link to a server lists its own, missing nothing.
      assert {:ok, %{"jobs" => [listed], "primary_missing" => nil}} =
               Router.route(v2("job.list"), operation_opts: opts)

      assert listed["job_id"] == view["job_id"]

      assert {:ok, polled} =
               Router.route(v2("job.get", %{"job_id" => view["job_id"]}), operation_opts: opts)

      assert polled["job_id"] == view["job_id"]
    end

    # M97 D28: a linked computer's job list is composed, as its sections are:
    # the server's jobs, asked within the composed deadline, then the ones this
    # computer started itself, whose ids name it as job.get takes them.
    test "on a linked computer job.list lists the server's jobs, then this computer's own",
         context do
      own = computer_jobs!(context)
      {:ok, %{"job_id" => "computer.job:" <> _rest = mine}} = blocked_job(own)
      theirs = server_job()
      test = self()

      forward = fn request, forward_opts ->
        send(test, {:asked, request, forward_opts})
        {:ok, %{"jobs" => [theirs], "primary_missing" => nil}}
      end

      assert {:ok, %{"jobs" => [^theirs, %{"job_id" => ^mine}], "primary_missing" => nil}} =
               Router.route(v2("job.list"),
                 primary_forward: forward,
                 operation_opts: [jobs: [server: own]]
               )

      assert_received {:asked, %{method: "job.list", params: %{}}, [deadline_ms: 5_000]}
    end

    test "while the server's jobs are missing, this computer's own are listed and why is said",
         context do
      own = computer_jobs!(context)
      {:ok, %{"job_id" => mine}} = blocked_job(own)

      unreachable = fn _request, _opts ->
        Placement.unreachable("garden-server", Placement.unreachable_sentence("garden-server"))
      end

      older = fn _request, _opts -> {:error, :daemon_too_old, %{"maximum_version" => 2}} end
      unread = fn _request, _opts -> {:ok, %{"sections" => []}} end

      for {forward, missing} <- [
            {unreachable, "The server garden-server is unreachable."},
            {older,
             "The server runs an older Fermix than this computer. It updates on its own once " <>
               "the app for each computer that keeps your backups carries the newer one."},
            {unread, "The server listed its jobs in a form this computer does not read."}
          ] do
        assert {:ok, %{"jobs" => [%{"job_id" => ^mine}], "primary_missing" => ^missing}} =
                 Router.route(v2("job.list"),
                   primary_forward: forward,
                   operation_opts: [jobs: [server: own]]
                 )
      end
    end

    test "a job this daemon does not retain answers unknown_job", %{operation_opts: opts} do
      params = %{"job_id" => "job:missing"}

      assert {:error, :unknown_job, %{"job_id" => "job:missing"}} =
               Router.route(v2("job.get", params), operation_opts: opts)

      assert {:error, :unknown_job, %{"job_id" => "job:missing"}} =
               Router.route(v2("job.cancel", params), operation_opts: opts)
    end

    test "cancelling stops the run and answers its terminal view", %{operation_opts: opts} do
      owner = self()

      probe = fn :anthropic, _probe_opts ->
        send(owner, :probing)

        receive do
          :never -> {:ok, %{model: "m", latency_ms: 1}}
        end
      end

      assert {:ok, started} =
               Router.route(v2("providers.probe.start", %{"provider" => "anthropic"}),
                 operation_opts: Keyword.put(opts, :probe, probe)
               )

      assert_receive :probing

      assert {:ok, cancelled} =
               Router.route(v2("job.cancel", %{"job_id" => started["job_id"]}),
                 operation_opts: opts
               )

      assert cancelled["status"] == "cancelled"
    end

    test "a second run of the same kind and name is busy", %{operation_opts: opts} do
      owner = self()

      probe = fn :anthropic, _probe_opts ->
        send(owner, :probing)

        receive do
          :never -> {:ok, %{model: "m", latency_ms: 1}}
        end
      end

      params = %{"provider" => "anthropic"}
      probe_opts = [operation_opts: Keyword.put(opts, :probe, probe)]

      assert {:ok, _first} = Router.route(v2("providers.probe.start", params), probe_opts)
      assert_receive :probing

      assert {:error, :busy, %{"operation" => "provider_probe"}} =
               Router.route(v2("providers.probe.start", params), probe_opts)
    end

    test "a sign-in answers with the job plus the url it minted", %{operation_opts: opts} do
      owner = self()

      login = fn login_opts ->
        :ok = Keyword.fetch!(login_opts, :opener).("https://auth.example/authorize")
        send(owner, {:opened, self()})

        receive do
          :finish -> {:ok, %{account: nil, plan_usage: :on}}
        end
      end

      seams = [
        login: login,
        live_model: fn :openai_codex, [] -> {:ok, %{model: "m", changed?: false}} end,
        reload: fn -> :ok end,
        promote: fn _provider -> :ok end
      ]

      assert {:ok, view} =
               Router.route(v2("auth.start", %{"provider" => "openai_codex"}),
                 operation_opts: Keyword.merge(opts, seams)
               )

      assert view["authorize_url"] == "https://auth.example/authorize"
      assert view["expires_in_ms"] == Jobs.budget_ms(:auth)
      assert_receive {:opened, pid}
      send(pid, :finish)
    end

    test "an import and a sign-out answer their own shapes", %{operation_opts: opts} do
      importer = fn -> {:ok, %{auth_mode: "oauth", tokens: %{}, expires_at: nil}} end

      # Every step the import runs after it answers is injected, because each
      # one reaches beyond this case: the route write and the promotion rewrite
      # the suite's `config.toml` through the real `Wizard`, the reload starts a
      # permanent `anthropic_oauth` manager under `Auth.TokenSupervisor`'s
      # dynamic supervisor that nothing reaps, and the token drop invalidates
      # the tree's own manager for every module that runs after this one. The
      # asserted view is the *started* one, so an uninjected step leaves no mark
      # here and fails `AuthCompletionTest` three cases at a time instead.
      assert {:ok, imported} =
               Router.route(v2("auth.import.start", %{"source" => "claude_code"}),
                 operation_opts:
                   opts
                   |> Keyword.put(:importer, importer)
                   |> Keyword.put(:set_auth_mode, fn :anthropic, :oauth -> {:ok, %{}} end)
                   |> Keyword.put(:reload, fn -> :ok end)
                   |> Keyword.put(:promote, fn _provider -> :ok end)
               )

      assert imported["kind"] == "auth_import"

      assert {:ok, %{"restart" => restart}} =
               Router.route(v2("auth.logout", %{"provider" => "openai_codex"}),
                 operation_opts:
                   Keyword.put(opts, :chatgpt_logout, fn [] -> {:ok, %{revoked: true}} end)
               )

      assert Enum.sort(Map.keys(restart)) == ~w(reasons required)
    end

    test "a model listing pages and never degrades to the catalog" do
      params = %{"provider" => "anthropic", "live" => false, "limit" => 1}

      assert {:ok, page} = Router.route(v2("providers.models.list", params))
      assert page["source"] == "catalog"
      assert page["truncated"] == true

      live = %{"provider" => "anthropic", "live" => true}

      assert {:ok, %{"source" => "catalog"}} = Router.route(v2("providers.models.list", live))

      ollama = %{"provider" => "ollama", "live" => true}
      failed = fn :ollama, _opts -> {:error, "connection refused"} end

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :unavailable, %{"capability" => "model_listing"}} =
                 Router.route(v2("providers.models.list", ollama),
                   operation_opts: [live_models: failed]
                 )
      end)
    end

    test "making a provider primary answers with restart and side effects" do
      opts = [operation_opts: [configured?: fn _id -> true end, commit: fn _id -> {:ok, %{}} end]]

      assert {:ok, result} =
               Router.route(v2("providers.set_primary", %{"provider" => "anthropic"}), opts)

      assert Enum.sort(Map.keys(result)) == ~w(restart side_effects)
    end

    test "the device operations answer their own results", %{operation_opts: opts} do
      permissions = fn -> {:ok, %{state: :not_installed}} end

      assert {:ok, view} =
               Router.route(v2("computer_use.permissions.get"),
                 operation_opts: Keyword.put(opts, :probe, permissions)
               )

      assert Enum.sort(Map.keys(view)) == ~w(input_control installed probed_at screen_capture)

      grant = fn -> {:ok, %{screen_capture: true, input_control: true}} end

      assert {:ok, granted} =
               Router.route(v2("computer_use.grant.start"),
                 operation_opts: Keyword.put(opts, :grant, grant)
               )

      assert granted["kind"] == "computer_use_grant"

      signin = [
        signin: fn -> {:ok, :signed_in} end,
        installed?: fn -> true end,
        browser_installed?: fn -> true end
      ]

      assert {:ok, started} =
               Router.route(v2("meetings.signin.start"),
                 operation_opts: Keyword.merge(opts, signin)
               )

      assert started["kind"] == "meetings_signin"

      install = [install: fn -> {:ok, "/tmp/compux"} end]

      assert {:ok, installing} =
               Router.route(
                 v2("capabilities.install.start", %{"target" => "computer_use_sidecar"}),
                 operation_opts: Keyword.merge(opts, install)
               )

      assert installing["kind"] == "capability_install"

      browser = [
        install: fn -> {:ok, "/tmp/fermix-meetbot"} end,
        install_browser: fn -> {:ok, :already} end,
        resolve: fn -> {:ok, %{path: "/tmp/chrome", label: "Google Chrome for Testing"}} end
      ]

      assert {:ok, downloading} =
               Router.route(v2("browser.install.start"),
                 operation_opts: Keyword.merge(opts, browser)
               )

      assert downloading["kind"] == "browser_install"
    end

    # M54 §12. The read, the grant (one named service) and the confirmation,
    # each against an injected helper and the case's own job registry.
    test "the iMessage operations answer their own results", %{operation_opts: opts} do
      probe = %{
        helper_version: "0.1.0",
        full_disk_access: :granted,
        db: :readable,
        automation: :granted,
        messages_running: true,
        signed_in: true,
        user_session: true,
        policy: :absent,
        self_aliases: nil
      }

      imessage =
        Keyword.merge(opts,
          macos?: true,
          installed?: fn -> true end,
          config: [owner_user_id: "+15551234567"],
          probe: fn -> {:ok, probe} end,
          grant: fn :automation -> {:ok, probe} end,
          policy_set: fn _policy ->
            {:ok, %{confirmed_at: "2026-10-01T10:00:00Z", posture: :dedicated_account}}
          end
        )

      assert {:ok, %{"installed" => true, "policy" => "absent"}} =
               Router.route(v2("imessage.permissions.get"), operation_opts: imessage)

      assert {:ok, %{"kind" => "imessage_grant"}} =
               Router.route(v2("imessage.grant.start", %{"service" => "automation"}),
                 operation_opts: imessage
               )

      assert {:ok, %{"kind" => "imessage_policy_confirm"}} =
               Router.route(v2("imessage.policy.confirm"), operation_opts: imessage)
    end

    test "the iMessage grant names its service and refuses anything else" do
      assert {:error, :invalid_params, %{"field" => "service"}} =
               Router.route(v2("imessage.grant.start"))

      assert {:error, :invalid_params, %{"field" => "extra"}} =
               Router.route(
                 v2("imessage.grant.start", %{"service" => "automation", "extra" => 1})
               )

      assert {:error, :invalid_params, %{"field" => "service", "sentence" => _sentence}} =
               Router.route(v2("imessage.grant.start", %{"service" => "contacts"}),
                 operation_opts: [macos?: true]
               )
    end

    # A linked computer's own job family: its ids name it (`computer.job:<id>`).
    defp computer_jobs!(context) do
      name = :"router_computer_jobs_#{:erlang.phash2(context.test)}"
      tasks = :"router_tasks_#{:erlang.phash2(context.test)}"

      start_supervised!({Jobs, name: name, task_supervisor: tasks, computer?: true}, id: name)
    end

    # A browser download that runs until the test ends.
    defp blocked_job(jobs) do
      run = fn _job_id, _report ->
        receive do
          :never_sent -> {:ok, %{}}
        end
      end

      Jobs.start(:browser_install, server: jobs, name: "browser", target: "browser", run: run)
    end

    # A job the server answers about, as its own job.list lists it.
    defp server_job do
      %{
        "job_id" => "job:2Kd9mQ",
        "kind" => "capability_install",
        "target" => "meetbot",
        "status" => "running",
        "phase" => "downloading",
        "progress" => nil,
        "budget_ms" => 900_000,
        "started_at" => "2031-05-03T09:00:00.000000Z",
        "finished_at" => nil,
        "result" => nil,
        "failure" => nil
      }
    end

    test "a no-parameter method refuses parameters rather than ignoring them" do
      for method <- ~w(job.list meetings.signin.start computer_use.grant.start
                       computer_use.permissions.get browser.install.start
                       imessage.permissions.get imessage.policy.confirm) do
        assert {:error, :invalid_params, %{"method" => ^method}} =
                 Router.route(v2(method, %{"extra" => 1})),
               "#{method} ignored an unexpected parameter"
      end
    end
  end

  # The parameter checks, not the plugin domain: every verb here is injected or
  # refused before it reaches the registry, so nothing in this block reads a
  # plugin store or a catalog.
  describe "plugin operations" do
    test "the listing is served whole, and takes no parameters" do
      reader = fn _opts -> {:ok, %{"plugins" => [], "oauth_clients" => []}} end

      assert {:ok, %{"plugins" => [], "oauth_clients" => []}} =
               Router.route(v2("plugins.list"), plugins_reader: reader)

      assert {:error, :invalid_params, %{"method" => "plugins.list"}} =
               Router.route(v2("plugins.list", %{"name" => "acme"}), plugins_reader: reader)
    end

    test "a listing the daemon could not build names the capability, never the reason" do
      reader = fn _opts -> {:error, {:unavailable, "plugins"}} end

      assert {:error, :unavailable, %{"capability" => "plugins"}} =
               Router.route(v2("plugins.list"), plugins_reader: reader)
    end

    test "every name-only verb refuses a request that names nothing" do
      for method <- ~w(
            plugins.enable plugins.disable plugins.disconnect plugins.install.start
            plugins.check.start plugins.workspaces.discover.start
          ) do
        assert {:error, :invalid_params, %{"field" => "name"}} = Router.route(v2(method, %{})),
               "#{method} answered a request with no plugin named"

        assert {:error, :invalid_params, %{"field" => "extra"}} =
                 Router.route(v2(method, %{"name" => "acme", "extra" => 1}))
      end
    end

    test "a workspace selection needs all four of its fields" do
      complete = %{
        "name" => "acme",
        "profile" => "read_only",
        "workspace_id" => "ws_a",
        "label" => "A"
      }

      for field <- ~w(name profile workspace_id) do
        assert {:error, :invalid_params, %{"field" => ^field}} =
                 Router.route(v2("plugins.workspace.select.start", Map.delete(complete, field)))
      end

      # An unnamed workspace is a display problem, not a configuration error, so
      # the empty label is legal and only an absent one is refused.
      assert {:error, :invalid_params, %{"field" => "label"}} =
               Router.route(v2("plugins.workspace.select.start", Map.delete(complete, "label")))
    end

    test "a sign-in client bounds its redirect port and takes no client secret" do
      params = %{"provider" => "google", "client_id" => "id", "redirect_port" => 70_000}

      assert {:error, :invalid_params, %{"field" => "redirect_port"}} =
               Router.route(v2("plugins.oauth_client.set", params))

      secret = %{"provider" => "google", "client_id" => "id", "client_secret" => "s"}

      assert {:error, :invalid_params, %{"field" => "client_secret"}} =
               Router.route(v2("plugins.oauth_client.set", secret))
    end

    # The region is a published id, so it is bounded like one rather than by the
    # generic text ceiling: an absent one is legal here and answered by the
    # operation, which is the half that knows whether the provider offers any.
    test "a sign-in client bounds the region it is given" do
      base = %{"provider" => "google", "client_id" => "id"}

      for region <- ["e", String.duplicate("x", 9), 5] do
        assert {:error, :invalid_params, %{"field" => "region"}} =
                 Router.route(v2("plugins.oauth_client.set", Map.put(base, "region", region))),
               "#{inspect(region)} was not refused"
      end

      # A well-formed region is inside the bound, so it reaches the operation,
      # which is the half that knows google offers no region to choose.
      assert {:error, :invalid_params, details} =
               Router.route(v2("plugins.oauth_client.set", Map.put(base, "region", "eu")))

      assert details["sentence"] =~ "no region to choose"
    end

    # A client older than this field sends no region at all, and a provider with
    # one region never needs it, so an absent one is the operation's question.
    test "a sign-in client with no region reaches the operation" do
      assert {:error, :invalid_params, %{"field" => field}} =
               Router.route(v2("plugins.oauth_client.set", base_client()))

      assert field != "region"
    end

    defp base_client, do: %{"provider" => "google", "client_id" => "id"}

    test "a setting write names its plugin and its key" do
      assert {:error, :invalid_params, %{"field" => "key"}} =
               Router.route(v2("plugins.setting.set", %{"name" => "acme", "value" => "x"}))

      assert {:error, :invalid_params, %{"field" => "extra"}} =
               Router.route(
                 v2("plugins.setting.set", %{
                   "name" => "acme",
                   "key" => "K",
                   "value" => "x",
                   "extra" => 1
                 })
               )
    end
  end

  # The parameter checks and the refusal mapping, not the pairing ceremony: the
  # provider is a fake that answers whatever the case hands it through its own
  # options, so nothing here starts the phone channel.
  describe "mobile operations" do
    test "every method answers through the provider it is handed" do
      session = mobile_session(:awaiting_scan)
      uri = "fermix://pair?v=2&secret=EXAMPLE"

      assert {:ok, %{"state" => "awaiting_scan", "uri" => ^uri}} =
               Router.route(v2("mobile.pair.start"), mobile({:ok, %{session: session, uri: uri}}))

      for {method, params} <- [
            {"mobile.pair.get", %{"session_id" => "pair:1"}},
            {"mobile.pair.decide", %{"session_id" => "pair:1", "approved" => false}},
            {"mobile.pair.cancel", %{"session_id" => "pair:1"}}
          ] do
        assert {:ok, %{"session_id" => "pair:1", "state" => "awaiting_scan"}} =
                 Router.route(v2(method, params), mobile({:ok, session})),
               "#{method} did not answer the session view"
      end

      assert {:ok, %{"devices" => []}} =
               Router.route(v2("mobile.devices.list"), mobile({:ok, []}))

      assert {:ok, %{"device_id" => "d1", "revoked" => true}} =
               Router.route(
                 v2("mobile.devices.revoke", %{"device_id" => "d1"}),
                 mobile({:ok, %{device_id: "d1"}})
               )
    end

    test "a status is published whole" do
      assert {:ok, view} = Router.route(v2("mobile.status"), mobile({:ok, mobile_status()}))

      assert Enum.sort(Map.keys(view)) ==
               ~w(apns enabled hold identity listener mdns paired_devices pairing
                  protocol_version refusal refused remote started tailnet)
    end

    test "the no-parameter methods refuse parameters rather than ignoring them" do
      for method <- ~w(mobile.status mobile.pair.start mobile.devices.list) do
        assert {:error, :invalid_params, %{"method" => ^method}} =
                 Router.route(v2(method, %{"extra" => 1}), mobile({:ok, []})),
               "#{method} ignored an unexpected parameter"
      end
    end

    test "a session method needs its id and nothing else" do
      for method <- ~w(mobile.pair.get mobile.pair.cancel) do
        assert {:error, :invalid_params, %{"field" => "session_id"}} =
                 Router.route(v2(method, %{}), mobile({:ok, mobile_session(:expired)}))

        assert {:error, :invalid_params, %{"field" => "extra"}} =
                 Router.route(
                   v2(method, %{"session_id" => "pair:1", "extra" => 1}),
                   mobile({:ok, mobile_session(:expired)})
                 )
      end
    end

    test "a decision needs a session id and a boolean" do
      session = mobile({:ok, mobile_session(:approved)})

      assert {:error, :invalid_params, %{"field" => "session_id"}} =
               Router.route(v2("mobile.pair.decide", %{"approved" => true}), session)

      for approved <- [nil, "yes", 1] do
        params = %{"session_id" => "pair:1", "approved" => approved}

        assert {:error, :invalid_params, %{"field" => "approved"}} =
                 Router.route(v2("mobile.pair.decide", params), session),
               "#{inspect(approved)} was taken as a decision"
      end

      assert {:error, :invalid_params, %{"field" => "approved"}} =
               Router.route(v2("mobile.pair.decide", %{"session_id" => "pair:1"}), session)

      params = %{"session_id" => "pair:1", "approved" => true, "extra" => 1}

      assert {:error, :invalid_params, %{"field" => "extra"}} =
               Router.route(v2("mobile.pair.decide", params), session)
    end

    test "a revoke needs a device id and nothing else" do
      reply = mobile({:ok, %{device_id: "d1"}})

      assert {:error, :invalid_params, %{"field" => "device_id"}} =
               Router.route(v2("mobile.devices.revoke", %{}), reply)

      assert {:error, :invalid_params, %{"field" => "extra"}} =
               Router.route(
                 v2("mobile.devices.revoke", %{"device_id" => "d1", "extra" => 1}),
                 reply
               )
    end

    test "a second window is busy" do
      assert {:error, :busy, %{"operation" => "mobile.pair"}} =
               Router.route(v2("mobile.pair.start"), mobile({:error, :pairing_active}))
    end

    test "a session this daemon does not retain answers its own code" do
      for {method, params} <- [
            {"mobile.pair.get", %{"session_id" => "pair:gone"}},
            {"mobile.pair.decide", %{"session_id" => "pair:gone", "approved" => true}},
            {"mobile.pair.cancel", %{"session_id" => "pair:gone"}}
          ] do
        assert {:error, :unknown_pairing_session, %{"session_id" => "pair:gone"}} =
                 Router.route(v2(method, params), mobile({:error, :unknown_pairing_session}))
      end
    end

    test "a refusal with a sentence rides invalid_params" do
      params = %{"session_id" => "pair:1", "approved" => true}

      assert {:error, :invalid_params,
              %{"field" => "session_id", "sentence" => "No phone is waiting for a decision."}} =
               Router.route(v2("mobile.pair.decide", params), mobile({:error, :request_missing}))

      assert {:error, :invalid_params,
              %{"field" => "device_id", "sentence" => "No paired phone has that id."}} =
               Router.route(
                 v2("mobile.devices.revoke", %{"device_id" => "d9"}),
                 mobile({:error, :device_not_found})
               )
    end

    # Each is a view with a sentence and no session, because nothing was opened.
    test "a start the operator can act on is a failed view, not an envelope" do
      refusals = [
        mobile_disabled: "unavailable",
        mobile_surface_refused: "unavailable",
        mobile_not_started: "unavailable",
        identity_unavailable: "refused",
        listener_unavailable: "internal_error",
        device_store_unavailable: "internal_error"
      ]

      for {reason, code} <- refusals do
        assert {:ok, view} = Router.route(v2("mobile.pair.start"), mobile({:error, reason}))

        assert %{"state" => "failed", "session_id" => nil, "uri" => nil} = view
        assert %{"code" => ^code, "sentence" => sentence} = view["failure"]
        assert is_binary(sentence) and sentence != ""
      end
    end

    test "a provider that is absent or exits names the capability, never the reason" do
      exits = fn -> exit(:noproc) end

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :unavailable, %{"capability" => "mobile"}} =
                 Router.route(v2("mobile.status"), operation_opts: [mobile: [provider: nil]])

        assert {:error, :unavailable, %{"capability" => "mobile"}} =
                 Router.route(v2("mobile.devices.list"), mobile(exits))
      end)
    end

    test "every mobile method is refused on a v1 session with the version it requires" do
      for method <- ~w(mobile.status mobile.pair.start mobile.pair.get mobile.pair.decide
                       mobile.pair.cancel mobile.devices.list mobile.devices.revoke) do
        assert {:error, :method_not_found, %{"method" => ^method, "requires" => 2}} =
                 Router.route(request(method), mobile({:ok, []}))
      end
    end
  end

  defmodule FakeMobileProvider do
    @moduledoc false

    def status(opts), do: answer(opts)
    def pair_start(opts), do: answer(opts)
    def pair_get(_session_id, opts), do: answer(opts)
    def pair_decide(_session_id, _approved, opts), do: answer(opts)
    def pair_cancel(_session_id, opts), do: answer(opts)
    def devices_list(opts), do: answer(opts)
    def devices_revoke(_device_id, opts), do: answer(opts)

    defp answer(opts) do
      case Keyword.fetch!(opts, :reply) do
        reply when is_function(reply, 0) -> reply.()
        reply -> reply
      end
    end
  end

  defp mobile(reply), do: [operation_opts: [mobile: [provider: FakeMobileProvider, reply: reply]]]

  defp mobile_session(state) do
    %{session_id: "pair:1", state: state, ttl_ms: nil, request: nil, outcome: nil, failure: nil}
  end

  defp mobile_status do
    %{
      enabled: false,
      started: false,
      refused: false,
      refusal: nil,
      hold: nil,
      listener: %{status: :down, reason: nil, port: 4031, bind: "0.0.0.0", candidates: []},
      mdns: :disabled,
      tailnet: %{detected: false, candidates: []},
      identity: %{present: false, fingerprint: nil},
      apns: %{enabled: false, credentials: :missing, delivery: :down, reason: nil},
      remote: %{state: :off},
      paired_devices: 0,
      protocol_version: 1,
      pairing: nil
    }
  end

  # M74 §5: the methods for the MCP servers the owner adds. Each refusal here
  # is answered before anything is read or written.
  describe "MCP server operations" do
    test "the listing takes no parameters" do
      assert {:error, :invalid_params, %{"method" => "mcp.servers.list"}} =
               Router.route(v2("mcp.servers.list", %{"name" => "fetch"}))
    end

    test "every name-only verb refuses a request that names nothing, or more" do
      for method <- ~w(
            mcp.servers.get mcp.servers.remove mcp.servers.enable mcp.servers.disable
            mcp.servers.check.start
          ) do
        assert {:error, :invalid_params, %{"field" => "name"}} = Router.route(v2(method, %{})),
               "#{method} answered a request with no server named"

        assert {:error, :invalid_params, %{"field" => "extra"}} =
                 Router.route(v2(method, %{"name" => "fetch", "extra" => 1}))
      end
    end

    test "a server's fields are a closed set, and a refusal names the field with a sentence" do
      assert {:error, :invalid_params, %{"field" => "draft_id"}} =
               Router.route(
                 v2("mcp.servers.update", %{"name" => "fetch", "draft_id" => "draft:1"})
               )

      params = %{"name" => "fetch", "transport" => "stdio", "url" => "https://x.dev/mcp"}

      assert {:error, :invalid_params, %{"field" => "url", "sentence" => sentence}} =
               Router.route(v2("mcp.servers.add", params))

      assert sentence == "A server on this Mac does not take this."
    end

    # Only an add takes a draft_id, and one no paste holds is refused with the
    # sentence the form shows.
    test "an add takes a draft_id, and refuses one no paste holds" do
      holder = :"router_test_drafts_#{System.unique_integer([:positive])}"
      start_supervised!({DraftValues, name: holder})
      params = %{"name" => "fetch", "transport" => "stdio", "command_line" => "sh"}

      assert {:error, :invalid_params, %{"field" => "draft_id", "sentence" => sentence}} =
               Router.route(v2("mcp.servers.add", Map.put(params, "draft_id", "draft:1")),
                 operation_opts: [draft_values: holder]
               )

      assert sentence == "This paste has expired. Paste it again."
    end

    test "an import scan takes nothing, and an import takes its servers alone" do
      assert {:error, :invalid_params, %{"method" => "mcp.servers.import.scan"}} =
               Router.route(v2("mcp.servers.import.scan", %{"source" => "cursor"}))

      assert {:error, :invalid_params, %{"field" => "extra"}} =
               Router.route(v2("mcp.servers.import", %{"servers" => [], "extra" => 1}))

      assert {:error, :invalid_params,
              %{"field" => "servers", "sentence" => "This is a list " <> _}} =
               Router.route(v2("mcp.servers.import", %{}))
    end

    test "a draft takes text and nothing else" do
      for params <- [%{}, %{"text" => 1}] do
        assert {:error, :invalid_params, %{"field" => "text"}} =
                 Router.route(v2("mcp.servers.draft", params))
      end

      assert {:error, :invalid_params, %{"field" => "extra"}} =
               Router.route(v2("mcp.servers.draft", %{"text" => "sh", "extra" => 1}))

      assert {:error, :invalid_params, %{"field" => "text", "sentence" => "Paste " <> _rest}} =
               Router.route(v2("mcp.servers.draft", %{"text" => " "}))
    end

    test "a tool switch names its server, its tool and a boolean" do
      complete = %{"name" => "linear", "tool" => "create_issue", "enabled" => false}

      for field <- ~w(name tool enabled) do
        assert {:error, :invalid_params, %{"field" => ^field}} =
                 Router.route(v2("mcp.servers.tool.set", Map.delete(complete, field)))
      end

      assert {:error, :invalid_params, %{"field" => "enabled"}} =
               Router.route(v2("mcp.servers.tool.set", %{complete | "enabled" => "off"}))

      assert {:error, :invalid_params, %{"field" => "extra"}} =
               Router.route(v2("mcp.servers.tool.set", Map.put(complete, "extra", 1)))
    end

    test "a protocol-1 session is told the methods need version 2" do
      assert {:error, :method_not_found, %{"method" => "mcp.servers.list", "requires" => 2}} =
               Router.route(request("mcp.servers.list"))
    end
  end

  # M98 G1b-3: Check again, the owner's word that an agent is signed in again.
  describe "coding_agents.check" do
    setup do
      home = FermixTestSupport.SafeRm.make_tmp_dir!("router-coding-harnesses")
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(home) end)

      path = MachineStore.path(home)
      store = start_supervised!({MachineStore, name: nil, path: path, open?: true})

      for vendor <- ~w(codex claude) do
        mark = %{marked_at: ~U[2026-03-14 09:26:53Z], run_id: "hr_0a1b2c3d4e5f"}
        :ok = MachineStore.put_mark(vendor, mark, server: store)
      end

      detections =
        Map.new(~w(codex claude antigravity), fn vendor ->
          {vendor, %{vendor: vendor, available?: true, version: "9.9", auth: :authenticated}}
        end)

      operation_opts = [
        probes: [
          harness_vendors: fn -> detections end,
          machine: fn -> "this computer" end,
          engine_role: fn -> :primary end
        ],
        sign_in: [path: path, vendor_opts: [codex_home: home, claude_config_dir: home]]
      ]

      %{store: store, operation_opts: operation_opts}
    end

    test "clears every agent's mark by default and answers the agents' row", ctx do
      assert {:ok, %{"results" => [row]}} =
               Router.route(v2("coding_agents.check"), operation_opts: ctx.operation_opts)

      assert row["target"] == "harness_vendors"
      assert Enum.all?(row["vendors"], &(&1["signed_out"] == false))
      assert MachineStore.marks(server: ctx.store) == {:ok, %{}}
    end

    test "clears only the agents it names", ctx do
      params = %{"vendors" => ["codex"]}

      assert {:ok, %{"results" => [_row]}} =
               Router.route(v2("coding_agents.check", params), operation_opts: ctx.operation_opts)

      assert {:ok, marks} = MachineStore.marks(server: ctx.store)
      assert Map.keys(marks) == ["claude"]
    end

    test "an agent it does not know, an empty list or another field is refused by field", ctx do
      for params <- [%{"vendors" => ["gemini"]}, %{"vendors" => []}, %{"vendors" => "codex"}] do
        assert {:error, :invalid_params, %{"field" => "vendors"}} =
                 Router.route(v2("coding_agents.check", params),
                   operation_opts: ctx.operation_opts
                 )
      end

      assert {:error, :invalid_params, %{"field" => "extra"}} =
               Router.route(v2("coding_agents.check", %{"extra" => 1}),
                 operation_opts: ctx.operation_opts
               )

      assert {:ok, %{"codex" => _codex, "claude" => _claude}} =
               MachineStore.marks(server: ctx.store)
    end

    test "a protocol-1 session is told it needs version 2" do
      assert {:error, :method_not_found, %{"method" => "coding_agents.check", "requires" => 2}} =
               Router.route(request("coding_agents.check"))
    end
  end

  defp v2(method, params \\ %{}), do: %{request(method, params) | protocol_version: 2}

  defp request(method, params \\ %{}) do
    %{
      request_id: "req-123",
      protocol_version: 1,
      method: method,
      params: params
    }
  end
end
