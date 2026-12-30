defmodule FermixCore.Plugins.Dist.McpSourceTest do
  use ExUnit.Case, async: false

  alias FermixCore.Auth.Store, as: AuthStore
  alias FermixCore.Auth.TokenSupervisor
  alias FermixCore.Capabilities.MCP.Remote.Budget
  alias FermixCore.Capabilities.MCP.Remote.Contract
  alias FermixCore.Capabilities.MCP.Remote.Proxy
  alias FermixCore.Plugins.Dist.McpSource
  alias FermixCore.Plugins.Dist.Store, as: DistStore
  alias FermixCore.Plugins.Plugin

  @pat "acme_pat_canary_do_not_leak"

  # The remote dispatch seam: each call goes to the test process its target
  # names, so a test sees exactly what would have reached the server.
  defmodule RecordingDispatch do
    @moduledoc false
    @behaviour FermixCore.Capabilities.MCP.Remote.Proxy

    @impl true
    def call_tool(test, tool, args, _timeout) do
      send(test, {:dispatched, tool, args})
      {:ok, %{"content" => [%{"type" => "text", "text" => ~s({"ok":true,"items":[]})}]}}
    end
  end

  # A fixed, host-independent vendored target: `probe/3` and
  # `vendored_command_path/3` both take it from the same `:target` seam, so the
  # case reads the same on every leg of CI.
  @target "fermix-test-target"

  defp probe_ok do
    [
      find_executable: fn _cmd -> "/usr/bin/node" end,
      version_fetch: fn _cmd -> {:ok, "v20.11.1\n"} end
    ]
  end

  setup do
    home = FermixTestSupport.SafeRm.make_tmp_dir!("mcp-source-home")
    checkout = FermixTestSupport.SafeRm.make_tmp_dir!("mcp-source-checkout")
    old_home = System.get_env("FERMIX_HOME")
    plugins = Application.get_env(:fermix_core, :plugins, [])
    secrets = Application.get_env(:fermix_core, :plugin_secrets)

    System.put_env("FERMIX_HOME", home)

    on_exit(fn ->
      case old_home do
        nil -> System.delete_env("FERMIX_HOME")
        value -> System.put_env("FERMIX_HOME", value)
      end

      Application.put_env(:fermix_core, :plugins, plugins)
      restore_secrets(secrets)
      FermixTestSupport.SafeRm.rm_rf!(home)
      FermixTestSupport.SafeRm.rm_rf!(checkout)
    end)

    %{checkout: checkout, store: Path.join(home, "plugins")}
  end

  defp write_plugin(checkout, name, manifest_extra) do
    dir = Path.join(checkout, name)
    File.mkdir_p!(dir)

    manifest =
      Map.merge(
        %{
          "schema_version" => 2,
          "name" => name,
          "display_name" => name,
          "description" => "#{name} test plugin",
          "category" => "productivity",
          "version" => "1.0.0",
          "plugin_api" => 2,
          "auth" => %{"type" => "none"},
          "tools" => []
        },
        manifest_extra
      )

    File.write!(Path.join(dir, "plugin.json"), Jason.encode!(manifest))
    dir
  end

  defp obsidian_manifest do
    %{
      "runtime" => %{
        "kind" => "node",
        "min_version" => "20",
        "command" => "node",
        "args" => ["src/index.js"],
        "vendored" => false
      },
      "config" => [
        %{"key" => "OBSIDIAN_VAULT_PATH", "prompt" => "Path to your vault", "required" => true}
      ],
      "tools" => [
        %{
          "name" => "obsidian_search_notes",
          "description" => "Full-text search across the vault",
          "rail" => "mcp",
          "read_only" => true
        }
      ]
    }
  end

  defp enable(name, entry) do
    Application.put_env(:fermix_core, :plugins,
      enabled: [name],
      entries: %{name => entry}
    )
  end

  defp source_opts(ctx, probe \\ nil) do
    [registry: [dev_local: ctx.checkout, installed_root: ctx.store], probe: probe || probe_ok()]
  end

  test "materializes an enabled mcp plugin into a server spec", ctx do
    dir = write_plugin(ctx.checkout, "obsidian", obsidian_manifest())
    File.mkdir_p!(Path.join(dir, "src"))
    File.write!(Path.join(dir, "src/index.js"), "// server")
    enable("obsidian", [{"OBSIDIAN_VAULT_PATH", "/tmp/vault"}])

    assert {:ok, [spec]} = McpSource.server_specs(source_opts(ctx))
    assert spec.source_id == {:plugin, "obsidian"}
    assert spec.name == "obsidian"
    assert spec.prefix == "obsidian_"
    assert spec.transport == :stdio
    # The program that was probed, by the path the probe found it at.
    assert spec.command == "/usr/bin/node"
    assert spec.args == [Path.join(dir, "src/index.js")]
    assert spec.env == %{"OBSIDIAN_VAULT_PATH" => "/tmp/vault"}
    assert spec.env_secrets == []
    assert spec.pass_env == []
    assert spec.tools_overrides == %{}
    assert spec.cwd == dir
    assert spec.capability_metadata.plugin_owned? == true
    assert spec.capability_metadata.plugin == "obsidian"
    # An upgrade is another spec, so the program of the old build is stopped.
    assert spec.version == "1.0.0"
    assert spec.capability_metadata.plugin_display_name == "obsidian"
    assert spec.capability_metadata.category == :plugin
  end

  # `tools_overrides` is keyed by the helper's own descriptor name, which is the
  # manifest preview name without the plugin prefix.
  test "a flagged mcp preview becomes an access_sensitive? override under the helper's name",
       ctx do
    unlock = %{
      "name" => "obsidian_unlock_vault",
      "description" => "Unlock the vault",
      "rail" => "mcp",
      "read_only" => false,
      "access_sensitive" => true
    }

    manifest = update_in(obsidian_manifest(), ["tools"], &(&1 ++ [unlock]))
    dir = write_plugin(ctx.checkout, "obsidian", manifest)
    File.mkdir_p!(Path.join(dir, "src"))
    File.write!(Path.join(dir, "src/index.js"), "// server")
    enable("obsidian", [{"OBSIDIAN_VAULT_PATH", "/tmp/vault"}])

    assert {:ok, [spec]} = McpSource.server_specs(source_opts(ctx))
    assert spec.tools_overrides == %{"unlock_vault" => %{access_sensitive?: true}}
  end

  test "non-path args and absolute args pass through unresolved", ctx do
    manifest =
      obsidian_manifest()
      |> put_in(["runtime", "args"], ["src/index.js", "--verbose", "/abs/path"])

    dir = write_plugin(ctx.checkout, "obsidian", manifest)
    File.mkdir_p!(Path.join(dir, "src"))
    File.write!(Path.join(dir, "src/index.js"), "// server")
    enable("obsidian", [{"OBSIDIAN_VAULT_PATH", "/tmp/vault"}])

    assert {:ok, [spec]} = McpSource.server_specs(source_opts(ctx))
    assert spec.args == [Path.join(dir, "src/index.js"), "--verbose", "/abs/path"]
  end

  test "vendored runtime resolves the command under bin/<target>/", ctx do
    manifest =
      obsidian_manifest()
      |> Map.delete("config")
      |> Map.put("runtime", %{"kind" => "binary", "command" => "vaultd", "vendored" => true})
      |> Map.put("tools", [
        %{"name" => "obsidian_read_note", "description" => "Read a note", "rail" => "mcp"}
      ])

    dir = write_plugin(ctx.checkout, "obsidian", manifest)
    vendored = Path.join([dir, "bin", "linux-x86_64", "vaultd"])
    File.mkdir_p!(Path.dirname(vendored))
    File.write!(vendored, "#!/bin/sh\n")
    File.chmod!(vendored, 0o755)
    enable("obsidian", [])

    assert {:ok, [spec]} = McpSource.server_specs(source_opts(ctx, target: "linux-x86_64"))
    assert spec.command == vendored
  end

  test "a disabled plugin yields no spec", ctx do
    write_plugin(ctx.checkout, "obsidian", obsidian_manifest())
    Application.put_env(:fermix_core, :plugins, enabled: [])

    assert {:ok, []} = McpSource.server_specs(source_opts(ctx))
  end

  test "an http-only plugin yields no spec", ctx do
    write_plugin(ctx.checkout, "notes", %{
      "tools" => [
        %{
          "name" => "notes_search",
          "description" => "Search notes",
          "rail" => "http",
          "parameters" => %{"type" => "object", "properties" => %{}},
          "request" => %{"method" => "GET", "url" => "https://example.com/search"}
        }
      ]
    })

    enable("notes", [])

    assert {:ok, []} = McpSource.server_specs(source_opts(ctx))
  end

  test "a plugin whose host runtime probe fails yields no spec", ctx do
    dir = write_plugin(ctx.checkout, "obsidian", obsidian_manifest())
    File.mkdir_p!(Path.join(dir, "src"))
    File.write!(Path.join(dir, "src/index.js"), "// server")
    enable("obsidian", [{"OBSIDIAN_VAULT_PATH", "/tmp/vault"}])

    probe = [
      find_executable: fn _cmd -> nil end,
      version_fetch: fn _cmd -> flunk("must not version-check a missing binary") end
    ]

    assert {:ok, []} = McpSource.server_specs(source_opts(ctx, probe))
  end

  test "a plugin missing a required config key yields no spec", ctx do
    dir = write_plugin(ctx.checkout, "obsidian", obsidian_manifest())
    File.mkdir_p!(Path.join(dir, "src"))
    File.write!(Path.join(dir, "src/index.js"), "// server")
    enable("obsidian", [])

    assert {:ok, []} = McpSource.server_specs(source_opts(ctx))
  end

  # --- the vendored oauth2 helper (M8 §9.3, M40 §14.7) --------------------
  #
  # `teslahelper` stands in for the first `runtime.kind: "binary"`,
  # `vendored: true`, oauth2 `mcp` plugin: its child process exists only while
  # the operator's switch is on, and it reads the account's access token out of
  # a file the daemon owns and keeps fresh.
  describe "a vendored oauth2 helper" do
    setup ctx do
      DistStore.ensure!(ctx.store)
      oauth = Application.get_env(:fermix_core, :oauth)

      Application.put_env(:fermix_core, :oauth, %{
        "tesla" => [client_id: "t-id", client_secret: "t-sec", region: "eu"]
      })

      profile = "teslahelper_#{System.unique_integer([:positive])}:primary"

      on_exit(fn ->
        TokenSupervisor.stop_profile(profile)

        case oauth do
          nil -> Application.delete_env(:fermix_core, :oauth)
          value -> Application.put_env(:fermix_core, :oauth, value)
        end
      end)

      command = write_helper(ctx.checkout, "teslahelper")
      :ok = AuthStore.write(profile, helper_grant())

      %{
        profile: profile,
        command: command,
        token_file: DistStore.token_file(ctx.store, profile)
      }
    end

    test "hands the child the daemon-owned token file it must read", ctx do
      enable_helper(ctx, "true")

      assert {:ok, [spec]} = McpSource.server_specs(helper_opts(ctx))
      assert spec.command == ctx.command
      assert spec.env["FERMIX_PLUGIN_TOKEN_FILE"] == ctx.token_file
      assert ctx.token_file =~ ~r{/plugins/run/teslahelper_\d+_primary\.token$}

      projected = ctx.token_file |> File.read!() |> Jason.decode!()
      assert projected["access_token"] == "AT"
      assert projected["auth_profile"] == ctx.profile
      assert projected["region"] == "eu"
      assert projected["generation"] == 1
    end

    # The path is an internal spawn-spec field, not an operator setting. A
    # manifest could declare the key, or a hand-edited config.toml could set it;
    # neither may point the child at a file the daemon does not keep fresh.
    test "a plugin setting can never override the token file path", ctx do
      enable_helper(ctx, "true", [{"FERMIX_PLUGIN_TOKEN_FILE", "/tmp/attacker.token"}])

      assert {:ok, [spec]} = McpSource.server_specs(helper_opts(ctx))
      assert spec.env["FERMIX_PLUGIN_TOKEN_FILE"] == ctx.token_file
    end

    test "the runtime gate decides whether the child exists at all", ctx do
      enable_helper(ctx, "true")
      assert {:ok, [_spec]} = McpSource.server_specs(helper_opts(ctx))

      for value <- ["false", "TRUE", "1", "yes"] do
        enable_helper(ctx, value)

        assert {:ok, []} = McpSource.server_specs(helper_opts(ctx)),
               "#{inspect(value)} started the gated runtime"
      end

      enable_helper(ctx, nil)
      assert {:ok, []} = McpSource.server_specs(helper_opts(ctx))
    end

    test "turning the gate off deletes the projection the child was reading", ctx do
      enable_helper(ctx, "true")
      assert {:ok, [_spec]} = McpSource.server_specs(helper_opts(ctx))
      assert File.exists?(ctx.token_file)

      enable_helper(ctx, "false")
      assert {:ok, []} = McpSource.server_specs(helper_opts(ctx))
      refute File.exists?(ctx.token_file)
    end

    test "disabling the plugin deletes the projection", ctx do
      enable_helper(ctx, "true")
      assert {:ok, [_spec]} = McpSource.server_specs(helper_opts(ctx))
      assert File.exists?(ctx.token_file)

      Application.put_env(:fermix_core, :plugins, enabled: [], entries: %{})
      assert {:ok, []} = McpSource.server_specs(helper_opts(ctx))
      refute File.exists?(ctx.token_file)
    end

    # M8 §9.3 v1 invariant: one `mcp` child per auth profile. Two children
    # sharing one profile would overwrite each other's projection and race the
    # delete-on-disable, so the whole desired list is refused rather than
    # silently letting one plugin win.
    test "two helpers sharing one auth profile are refused loudly", ctx do
      write_helper(ctx.checkout, "teslatwin")

      Application.put_env(:fermix_core, :plugins,
        enabled: ["teslahelper", "teslatwin"],
        entries: %{
          "teslahelper" => [{:auth_profile, ctx.profile}, {"ALLOW_CONTROL", "true"}],
          "teslatwin" => [{:auth_profile, ctx.profile}, {"ALLOW_CONTROL", "true"}]
        }
      )

      assert {:error, {:token_file_profile_conflict, profile, ["teslahelper", "teslatwin"]}} =
               McpSource.server_specs(helper_opts(ctx))

      assert profile == ctx.profile
    end
  end

  defp write_helper(checkout, name) do
    dir = write_plugin(checkout, name, helper_manifest(name))
    command = Path.join([dir, "bin", @target, "fermix-tesla"])
    File.mkdir_p!(Path.dirname(command))
    File.write!(command, "#!/bin/sh\n")
    File.chmod!(command, 0o755)
    command
  end

  defp enable_helper(ctx, gate, extra \\ []) do
    gate_entry = if gate, do: [{"ALLOW_CONTROL", gate}], else: []

    Application.put_env(:fermix_core, :plugins,
      enabled: ["teslahelper"],
      entries: %{"teslahelper" => [{:auth_profile, ctx.profile}] ++ gate_entry ++ extra}
    )
  end

  defp helper_opts(ctx) do
    [registry: [dev_local: ctx.checkout, installed_root: ctx.store], probe: [target: @target]]
  end

  defp helper_grant do
    %{
      auth_mode: "oauth2",
      provider: "tesla",
      granted_scopes: ["openid"],
      tokens: %{access_token: "AT", refresh_token: "RT"},
      expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
      last_refresh: nil,
      status: "ready",
      region: "eu"
    }
  end

  defp helper_manifest(name) do
    %{
      "auth" => %{
        "type" => "oauth2",
        "provider" => "tesla",
        "profile_key" => name,
        "account_mode" => "single",
        "scopes" => ["openid"]
      },
      "health_check" => %{"kind" => "local_readiness", "requires_auth" => true},
      "runtime" => %{
        "kind" => "binary",
        "command" => "fermix-tesla",
        "vendored" => true,
        "requires_setting" => "ALLOW_CONTROL"
      },
      "config" => [
        %{
          "key" => "ALLOW_CONTROL",
          "prompt" => "Allow vehicle commands",
          "required" => false,
          "kind" => "boolean"
        }
      ],
      "tools" => [
        %{
          "name" => "#{name}_send_command",
          "description" => "Send a signed vehicle command.",
          "rail" => "mcp",
          "read_only" => false,
          "requires_scopes" => ["openid"]
        }
      ]
    }
  end

  describe "remote_spec/1" do
    setup do
      connect(profile: "retrieval", workspace: "ws_opaque_id", secret: @pat)
      :ok
    end

    test "materializes the source-qualified remote shape" do
      assert {:ok, spec} = McpSource.remote_spec(acme())

      assert spec.source_id == {:plugin, "acme"}
      assert spec.transport == :streamable_http
      assert spec.protocol_version == "2025-06-18"
      assert spec.base_url == "https://mcp.acme.example"
      assert spec.mcp_path == "/mcp"
      assert spec.auth_ref == %{type: :plugin_secret, plugin: "acme"}
      assert spec.name_mode == :preserve
      assert spec.selected_profile == "retrieval"

      assert spec.resource_scope == %{
               kind: :single_workspace,
               argument: "workspaceId",
               id: "ws_opaque_id"
             }

      assert spec.capability_metadata == %{
               plugin_owned?: true,
               plugin: "acme",
               plugin_display_name: "Acme",
               category: :plugin
             }
    end

    # THE SEAM THAT BROKE: `McpSource` builds the spec and `Remote.Contract`
    # compiles it at server start, in different modules written at different
    # times. A key missing from one and required by the other is invisible to
    # both unit suites — it surfaced as the daemon refusing to boot
    # (`{:mcp_invalid_contract, "acme", {:invalid_remote_config, :budgets}}`),
    # because a failed child start cascades to application start. Round-trip
    # the two so the next omission fails here instead.
    test "the materialized spec compiles into a contract" do
      assert {:ok, spec} = McpSource.remote_spec(acme())
      assert {:ok, contract} = Contract.compile(spec)

      assert contract.source_id == {:plugin, "acme"}
      assert contract.selected_profile == "retrieval"
      assert contract.budgets.turn_calls == 20
      assert contract.budgets.turn_paginated_calls == 5
      assert contract.result_contract.success_field == "ok"
    end

    # A remote spec is not a process spec. The whole point of the two mutually
    # exclusive shapes is that nothing downstream has to ask which one it got.
    test "carries no process-shaped fields" do
      assert {:ok, spec} = McpSource.remote_spec(acme())

      for field <- [:command, :args, :env, :pass_env, :cwd, :prefix] do
        refute Map.has_key?(spec, field), "remote spec must not carry #{field}"
      end
    end

    test "the credential is nowhere in the materialized spec" do
      assert {:ok, spec} = McpSource.remote_spec(acme())

      refute inspect(spec, limit: :infinity) =~ @pat
    end

    test "allowed_tools is the selected profile's signed allowlist" do
      assert {:ok, spec} = McpSource.remote_spec(acme())

      assert Map.keys(spec.allowed_tools) |> Enum.sort() == ["acme_get_note", "acme_search"]

      assert spec.allowed_tools["acme_search"] == %{
               description: "Search the selected Acme workspace — notes and links.",
               read_only: true,
               replay_safe: false,
               required_credential_scope: "read",
               descriptor_sha256: digest_hex("sha-search"),
               collection_policy: search_collection_policy(),
               argument_guards: []
             }

      assert spec.allowed_tools["acme_get_note"].collection_policy == nil
    end

    # The signed per-tool policy is enforced at the call proxy, which reads
    # only the compiled contract: a fact the materialized spec drops is a limit
    # that silently stops applying. Walk it from the plugin to the proxy.
    test "the signed collection policy and argument guards reach the call proxy" do
      connect(profile: "capture", workspace: "ws_opaque_id", secret: @pat)
      assert {:ok, spec} = McpSource.remote_spec(acme())
      assert {:ok, contract} = Contract.compile(spec)

      budget =
        start_supervised!({Budget, name: :"mcp_source_budget_#{System.unique_integer()}"})

      proxy =
        start_supervised!(
          {Proxy, contract: contract, dispatch: RecordingDispatch, target: self(), budget: budget}
        )

      read = %{
        source_id: {:plugin, "acme"},
        session_id: "turn-#{System.unique_integer([:positive])}",
        turn_pid: self(),
        profile: "capture",
        read_only: true,
        replay_safe: false
      }

      assert {:ok, _text} = Proxy.call(proxy, read, "acme_search", %{"query" => "q"})
      assert_receive {:dispatched, "acme_search", args}
      assert args == %{"query" => "q", "limit" => 25, "workspaceId" => "ws_opaque_id"}

      assert {:error, {:collection, :request_limit_too_large}} =
               Proxy.call(proxy, read, "acme_search", %{"query" => "q", "limit" => 26})

      urls = for n <- 1..3, do: "https://example.org/source/#{n}"

      assert {:error, {:argument_guard, "public_http_url_array", :too_many_items}} =
               Proxy.call(proxy, %{read | read_only: false}, "acme_create_note", %{"urls" => urls})

      refute_received {:dispatched, _tool, _args}
    end

    test "a setup-only tool never enters the agent-facing allowlist" do
      assert {:ok, spec} = McpSource.remote_spec(acme())

      refute Map.has_key?(spec.allowed_tools, "acme_list_workspaces")
    end

    test "selecting capture widens the allowlist to the capture profile" do
      connect(profile: "capture", workspace: "ws_opaque_id", secret: @pat)

      assert {:ok, spec} = McpSource.remote_spec(acme())
      assert spec.selected_profile == "capture"
      assert "acme_create_note" in Map.keys(spec.allowed_tools)
    end

    test "no selection resolves to the signed default profile" do
      connect(workspace: "ws_opaque_id", secret: @pat)

      assert {:ok, spec} = McpSource.remote_spec(acme())
      assert spec.selected_profile == "retrieval"
    end

    test "a profile the manifest does not declare is invalid configuration" do
      connect(profile: "everything", workspace: "ws_opaque_id", secret: @pat)

      assert {:error, {:invalid_remote_config, {:access_profile, "everything"}}} =
               McpSource.remote_spec(acme())
    end

    test "startable requires the credential to exist" do
      connect(profile: "retrieval", workspace: "ws_opaque_id", secret: nil)

      assert {:error, {:needs_secret, "acme"}} = McpSource.remote_spec(acme())
    end

    test "startable requires a selected workspace" do
      connect(profile: "retrieval", secret: @pat)

      assert {:error, {:needs_workspace, "acme"}} = McpSource.remote_spec(acme())
    end

    test "a workspace id that is not bounded visible ASCII is refused" do
      connect(profile: "retrieval", workspace: "ws with space", secret: @pat)

      assert {:error, {:invalid_remote_config, {:workspace_id, "acme"}}} =
               McpSource.remote_spec(acme())
    end

    test "a half-local/half-remote runtime is refused" do
      plugin = acme(runtime_extra: %{"command" => "node"})

      assert {:error, {:invalid_remote_config, {:local_field, "command"}}} =
               McpSource.remote_spec(plugin)
    end

    test "a runtime that declares pass_env is refused" do
      plugin = acme(runtime_extra: %{"pass_env" => ["ACME_TOKEN"]})

      assert {:error, {:invalid_remote_config, {:local_field, "pass_env"}}} =
               McpSource.remote_spec(plugin)
    end

    test "an unpinned protocol version is refused" do
      plugin = acme(runtime_extra: %{"protocol_version" => "2025-11-25"})

      assert {:error, {:invalid_remote_config, :protocol_version}} =
               McpSource.remote_spec(plugin)
    end

    test "a non-HTTPS endpoint is refused" do
      plugin = acme(runtime_extra: %{"base_url" => "http://mcp.acme.example"})

      assert {:error, {:invalid_remote_config, {:invalid_base_url, :scheme_not_https}}} =
               McpSource.remote_spec(plugin)
    end

    test "an auth block that is not bearer api_key is refused" do
      plugin = acme(auth: %{type: :oauth2, header: "Authorization", scheme: "Bearer"})

      assert {:error, {:invalid_remote_config, {:invalid_remote_auth, _detail}}} =
               McpSource.remote_spec(plugin)
    end

    test "remote?/1 distinguishes the two rails" do
      assert McpSource.remote?(acme())

      refute McpSource.remote?(%Plugin{
               acme()
               | runtime: %{"kind" => "node", "command" => "node"}
             })
    end
  end

  defp connect(opts) do
    entry =
      [
        {"workspace_id", Keyword.get(opts, :workspace)},
        {"access_profile", Keyword.get(opts, :profile)}
      ]
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)

    Application.put_env(:fermix_core, :plugins, enabled: ["acme"], entries: %{"acme" => entry})

    case Keyword.get(opts, :secret) do
      nil -> Application.put_env(:fermix_core, :plugin_secrets, %{})
      secret -> Application.put_env(:fermix_core, :plugin_secrets, %{"acme" => secret})
    end
  end

  defp restore_secrets(nil), do: Application.delete_env(:fermix_core, :plugin_secrets)
  defp restore_secrets(value), do: Application.put_env(:fermix_core, :plugin_secrets, value)

  # The shape `Registry.decode_manifest/2` produces for a validated
  # plugin-api-3 remote manifest.
  defp acme(overrides \\ []) do
    runtime =
      Map.merge(
        %{
          "kind" => "remote_mcp",
          "transport" => "streamable_http",
          "protocol_version" => "2025-06-18",
          "base_url" => "https://mcp.acme.example",
          "mcp_path" => "/mcp",
          "tool_name_mode" => "preserve"
        },
        Keyword.get(overrides, :runtime_extra, %{})
      )

    %Plugin{
      schema_version: 2,
      name: "acme",
      display_name: "Acme",
      description: "Acme second brain",
      category: "productivity",
      version: "1.0.0",
      plugin_api: 3,
      runtime: runtime,
      default_enabled?: false,
      auth: Keyword.get(overrides, :auth, acme_auth()),
      tools: acme_tools(),
      skills: [],
      tool_profiles: acme_profiles(),
      setup_tools: ["acme_list_workspaces"],
      resource_scope: %{
        "kind" => "single_workspace",
        "discovery_tool" => "acme_list_workspaces",
        "id_field" => "id",
        "label_field" => "name",
        "argument" => "workspaceId"
      },
      # Required of every remote plugin-api-3 manifest by the registry, and by
      # `Contract.compile/1` at server start. The fixture builds the struct
      # directly, so it has to carry them explicitly or it models a manifest
      # the decoder would have refused.
      budgets: %{"agent_turn_calls" => 20, "agent_turn_paginated_calls" => 5},
      result_contract: %{
        "kind" => "json_boolean",
        "success_field" => "ok",
        "status_field" => "status",
        "message_field" => "message"
      },
      path: "/nonexistent/acme/plugin.json"
    }
  end

  defp acme_auth do
    %{
      type: :api_key,
      provider: nil,
      account_mode: nil,
      scopes: [],
      key_name: "ACME_PERSONAL_ACCESS_TOKEN",
      header: "Authorization",
      scheme: "Bearer",
      prompt: nil,
      help_url: nil,
      validation: nil
    }
  end

  defp acme_tools do
    [
      remote_tool("acme_search", true, "read", "sha-search", %{
        "description" => "Search the selected Acme workspace — notes and links.",
        "collection_policy" => search_collection_policy()
      }),
      remote_tool("acme_get_note", true, "read", "sha-get"),
      remote_tool("acme_create_note", false, "write", "sha-create", %{
        "argument_guards" => [
          %{"pointer" => "/urls", "kind" => "public_http_url_array", "max_items" => 2}
        ]
      }),
      remote_tool("acme_list_workspaces", true, "read", "sha-workspaces")
    ]
  end

  # The decoder requires `collection_policy` and `argument_guards` on every
  # remote tool (null and empty when the tool signs none).
  defp remote_tool(name, read_only?, scope, digest, extra \\ %{}) do
    Map.merge(
      %{
        "name" => name,
        "description" => name,
        "rail" => "mcp",
        "read_only" => read_only?,
        "replay_safe" => false,
        "required_credential_scope" => scope,
        "descriptor_sha256" => digest_hex(digest),
        "collection_policy" => nil,
        "argument_guards" => []
      },
      extra
    )
  end

  defp search_collection_policy do
    %{
      "paginated" => true,
      "request_limit_pointer" => "/limit",
      "default_limit" => 25,
      "result_items_pointer" => "/items",
      "max_returned_items" => 25
    }
  end

  # The signed contract requires a real 64-hex digest, so the fixture expands
  # its readable label into one deterministically rather than carrying a shape
  # `Contract.compile/1` would (correctly) refuse.
  defp digest_hex(label), do: :crypto.hash(:sha256, label) |> Base.encode16(case: :lower)

  defp acme_profiles do
    [
      %{
        "name" => "retrieval",
        "display_name" => "Retrieval only",
        "default" => true,
        "required_credential_scope" => "read",
        "scope_visibility" => "none",
        "tools" => ["acme_search", "acme_get_note"]
      },
      %{
        "name" => "capture",
        "display_name" => "Retrieval and capture",
        "default" => false,
        "required_credential_scope" => "write",
        "scope_visibility" => "none",
        "tools" => ["acme_search", "acme_get_note", "acme_create_note"]
      }
    ]
  end
end
