defmodule FermixCore.Management.PluginsTest do
  @moduledoc """
  The `plugins.*` surface (M34 native setup §5.6, §7.3).

  Nothing here downloads, signs in, or opens a socket: the installer, the health
  probe, the workspace discovery and the workspace binding are all injected, and
  the two write verbs that persist run against a tmp `FERMIX_HOME` through the
  real writer, which is the half a stub would hide.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.Auth.ClientRejection
  alias FermixCore.Auth.Store, as: AuthStore
  alias FermixCore.Capabilities.MCP.RuntimeStatus
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.ComputerUse.SidecarInstaller
  alias FermixCore.Management.Auth, as: ManagementAuth
  alias FermixCore.Management.Jobs
  alias FermixCore.Management.Plugins
  alias FermixCore.Management.Plugins.Connection
  alias FermixCore.Management.Plugins.Discovery
  alias FermixCore.Management.Plugins.Row
  alias FermixCore.Management.Secrets
  alias FermixCore.Plugins.CanonicalJson
  alias FermixCore.Plugins.Config, as: PluginConfig
  alias FermixCore.Plugins.Dist.McpSource
  alias FermixCore.Plugins.Dist.Store, as: DistStore
  alias FermixCore.Plugins.Registry, as: PluginRegistry
  alias FermixCore.Plugins.Status
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Setup.RestartState
  alias FermixTestSupport.DistFixtures
  alias FermixTestSupport.DistVerifierStub
  alias FermixTestSupport.NamedAgent
  alias FermixTestSupport.NamedTest
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.SecretWriterStub

  @bundled "google_calendar"
  @remote "workspacedemo"
  @configurable "settingdemo"
  @gated "gatedemo"
  @regional "regiondemo"
  @runtime_gated "rtgatedemo"
  @host_runtime "nodedemo"

  # A job's end is read off its view: how long a busy runner has to reach it,
  # and how often the test looks.
  @arrival_ms 10_000
  @poll_ms 10

  @helper_status :management_plugins_helper_status
  @helper_script :management_plugins_helper_script
  @helper_test :management_plugins_helper_test

  # Stands in for `MCP.Supervisor`: each start takes the next step of the test's
  # script, registers an owner as a transport does, and tells the test.
  defmodule HelperTree do
    @moduledoc false

    alias FermixCore.Capabilities.MCP.RuntimeStatus

    @status :management_plugins_helper_status
    @script :management_plugins_helper_script

    def subtree_alive?(_source_id), do: Agent.get(@script, & &1.alive?)

    def restart_server(source_id) do
      case Agent.get_and_update(@script, fn %{steps: [step | rest]} = script ->
             {step, %{script | steps: rest}}
           end) do
        {:error, reason} -> {:error, reason}
        step -> start(step, source_id)
      end
    end

    defp start(step, source_id) do
      owner = Process.whereis(@script)
      {:ok, generation} = RuntimeStatus.register_owner(@status, source_id, owner)
      :ok = settle(step, source_id, generation)
      send(:management_plugins_helper_test, {:helper_started, source_id, generation})
      {:ok, owner}
    end

    defp settle(:connecting, _source_id, _generation), do: :ok

    defp settle({:exited, tail}, source_id, generation),
      do: RuntimeStatus.put_exited(@status, source_id, generation, tail)
  end

  # A target no host is, so the daemon's own probe never finds this fixture's
  # vendored binary and `mix test` cannot spawn an MCP child.
  @runtime_target "fermix-test-target"

  setup {FermixTestSupport.AppSettings, :restore_on_exit}

  setup do
    home = System.get_env("FERMIX_HOME")
    plugins = Application.get_env(:fermix_core, :plugins)
    oauth = Application.get_env(:fermix_core, :oauth)
    secrets = Application.get_env(:fermix_core, :plugin_secrets)
    writer = Application.get_env(:fermix_core, :secret_writer)

    tmp = SafeRm.make_tmp_dir!("management_plugins_home")
    System.put_env("FERMIX_HOME", tmp)
    Application.put_env(:fermix_core, :plugins, [])
    Application.put_env(:fermix_core, :oauth, %{})
    Application.put_env(:fermix_core, :plugin_secrets, %{})
    Application.put_env(:fermix_core, :secret_writer, SecretWriterStub)
    SecretWriterStub.reset()

    on_exit(fn ->
      RuntimeStatus.clear(RuntimeStatus, {:plugin, @remote})
      restore(:fermix_core, :plugins, plugins)
      restore(:fermix_core, :oauth, oauth)
      restore(:fermix_core, :plugin_secrets, secrets)
      restore(:fermix_core, :secret_writer, writer)
      SecretWriterStub.reset()

      case home do
        nil -> System.delete_env("FERMIX_HOME")
        value -> System.put_env("FERMIX_HOME", value)
      end

      SafeRm.rm_rf!(tmp)
    end)

    %{home: tmp, discovery: start_discovery()}
  end

  describe "list/1" do
    test "publishes the registry as installed rows and the rest of the catalog as available ones" do
      {:ok, %{"plugins" => rows}} = Plugins.list()

      installed = row(rows, @bundled)

      assert installed["installed"] == true
      assert installed["enabled"] == false
      assert installed["title"] == "Google Calendar"
      assert installed["auth_kind"] == "oauth"
      assert installed["auth_provider"] == "google"
      assert installed["status"] == "not_configured"
      assert installed["status_sentence"] == "Installed and turned off."
      assert installed["primary_verb"] == "Turn on"
      assert is_binary(installed["summary"])

      available = row(rows, "notion")

      assert available["installed"] == false
      assert available["status"] == "available"
      assert available["status_sentence"] == "Not installed."
      assert available["primary_verb"] == "Install…"
      assert available["verbs"] == ["Install…"]
    end

    # A row a client cannot decode is worse than a row it never sees, so both
    # halves of the union publish exactly one shape.
    test "both halves of the union publish the same fields" do
      {:ok, %{"plugins" => rows}} = Plugins.list()

      installed = rows |> Enum.filter(& &1["installed"]) |> List.first()
      available = rows |> Enum.reject(& &1["installed"]) |> List.first()

      assert Enum.sort(Map.keys(installed)) == Enum.sort(Map.keys(available))
    end

    # Computer use is a settings pane with its own switch. A row here would be a
    # second writer of one daemon key, and the browser door drops it for the same
    # reason.
    test "the native driver sidecar never appears as an integration" do
      {:ok, %{"plugins" => rows}} = Plugins.list()

      refute Enum.any?(rows, &(&1["name"] == SidecarInstaller.plugin_name()))
    end

    test "a sign-in client is published only where a plugin needs one" do
      {:ok, %{"oauth_clients" => clients}} = Plugins.list()

      providers = Enum.map(clients, & &1["provider"])

      assert "google" in providers
      assert "github" in providers
      # The Slack plugin authenticates with a bot token, so it names no OAuth
      # provider and its client row must not appear.
      refute "slack" in providers
      assert Enum.all?(clients, &(&1["configured"] == false))
      assert Enum.all?(clients, &(&1["redirect_port"] == nil))
    end

    test "a client identifier remains editable when its secret is absent" do
      Application.put_env(:fermix_core, :oauth, %{"google" => [client_id: "public-client"]})

      {:ok, %{"oauth_clients" => clients}} = Plugins.list()
      google = Enum.find(clients, &(&1["provider"] == "google"))

      assert google["client_id"] == "public-client"
      assert google["secret_present"] == false
      assert google["configured"] == false
    end

    test "a stored secret is present independently of a complete client" do
      Application.put_env(:fermix_core, :oauth, %{"google" => [client_secret: "private-secret"]})

      {:ok, %{"oauth_clients" => clients}} = Plugins.list()
      google = Enum.find(clients, &(&1["provider"] == "google"))

      assert google["client_id"] == nil
      assert google["secret_present"] == true
      assert google["configured"] == false
      refute Jason.encode!(clients) =~ "private-secret"
    end

    test "a client secret the store could not give back is not present" do
      Application.put_env(:fermix_core, :oauth, %{
        "google" => [client_id: "public-client", client_secret: "@keyring"]
      })

      {:ok, %{"oauth_clients" => clients}} = Plugins.list()
      google = Enum.find(clients, &(&1["provider"] == "google"))

      assert google["client_id"] == "public-client"
      assert google["secret_present"] == false
      assert google["configured"] == false
    end

    test "a client row carries its provider's own name" do
      {:ok, %{"oauth_clients" => clients}} = Plugins.list()

      assert Enum.find(clients, &(&1["provider"] == "github"))["label"] == "GitHub"
      assert Enum.find(clients, &(&1["provider"] == "google"))["label"] == "Google"
    end

    test "a stored client id and secret make the client configured" do
      Application.put_env(:fermix_core, :oauth, %{
        "google" => [
          client_id: "123.apps.googleusercontent.com",
          client_secret: "s",
          redirect_port: 1455
        ]
      })

      {:ok, %{"oauth_clients" => clients}} = Plugins.list()
      google = Enum.find(clients, &(&1["provider"] == "google"))

      assert google["configured"] == true
      assert google["redirect_port"] == 1455
    end

    # The consent sentence is the field the catalog shipped wrong once: a hosted
    # plugin rendering the local-process line tells the operator their content
    # stays on this Mac when it does not.
    test "the consent sentence names where the plugin's code actually runs", %{home: home} do
      catalog = [index_opts: [seed_path: catalog_with_hosted(home)]]
      {:ok, %{"plugins" => rows}} = Plugins.list(dist_opts: catalog)

      assert row(rows, @bundled)["consent_sentence"] == "Runs inside Fermix on this Mac."
      assert row(rows, @bundled)["remote_disclosure"] == nil

      hosted = row(rows, "acme")
      assert hosted["installed"] == false
      assert hosted["runtime_kind"] == "remote_mcp"
      assert hosted["consent_sentence"] == "Runs on the plugin's own servers, not on this Mac."
      assert hosted["remote_disclosure"] =~ "leave this Mac"

      separate = row(rows, "obsidian")
      assert separate["runtime_kind"] == "local_stdio"
      assert separate["consent_sentence"] == "Runs on this Mac as a separate process."
    end

    # The catalog half above spells a local runtime as `local_stdio`; the
    # installed half read the manifest, whose spelling is how the process
    # starts, so every installed local plugin said it ran inside Fermix while
    # its helper ran beside it.
    test "an installed local plugin says it runs as a separate process", %{home: home} do
      install_runtime_gated(home)

      {:ok, %{"plugins" => rows}} = Plugins.list()
      local = row(rows, @runtime_gated)

      assert local["runtime_kind"] == "local_stdio"
      assert local["consent_sentence"] == "Runs on this Mac as a separate process."
      assert local["remote_disclosure"] == nil
    end

    test "an installed remote plugin publishes its access profiles and its binding", %{home: home} do
      install_remote(home)

      {:ok, %{"plugins" => rows}} = Plugins.list()
      hosted = row(rows, @remote)

      assert hosted["runtime_kind"] == "remote_mcp"
      assert hosted["auth_kind"] == "api_key"

      assert hosted["access_profiles"] == [
               %{"id" => "retrieval", "label" => "Retrieval only", "write" => false},
               %{"id" => "capture", "label" => "Retrieval and capture", "write" => true}
             ]

      assert hosted["workspaces"] == []
      assert hosted["workspace_id"] == nil
    end

    test "the live runtime table refines a plugin the local ladder calls startable", %{home: home} do
      install_remote(home)
      enable_remote()

      entries = %{{:plugin, @remote} => %{status: :remote_unreachable}}
      {:ok, %{"plugins" => rows}} = Plugins.list(runtime_entries: fn -> entries end)

      assert row(rows, @remote)["status"] == "remote_unreachable"

      assert row(rows, @remote)["status_sentence"] ==
               "Turned on, but its service could not be reached."
    end

    # The local ladder answers whether the plugin can start at all. A live table
    # that outranked it would report a connection for a plugin with no token.
    test "the live table never outranks a plugin that cannot start", %{home: home} do
      install_remote(home)

      entries = %{{:plugin, @remote} => %{status: :ready}}
      {:ok, %{"plugins" => rows}} = Plugins.list(runtime_entries: fn -> entries end)

      assert row(rows, @remote)["status"] == "not_configured"
    end

    test "republishes what the last workspace discovery found", %{home: home, discovery: server} do
      install_remote(home)
      :ok = Discovery.record(@remote, [%{id: "ws_alpha", label: "Alpha"}], discovery: server)

      {:ok, %{"plugins" => rows}} = Plugins.list(discovery: server)

      assert row(rows, @remote)["workspaces"] == [%{id: "ws_alpha", label: "Alpha"}]
    end
  end

  describe "vocabulary" do
    # Hand-maintained sentence tables rot. This derives the case set from the two
    # modules that mint statuses, so one added there fails here rather than
    # reaching a surface with no words for it.
    test "every status the daemon can answer with carries a sentence" do
      minted = Enum.uniq(Status.statuses() ++ RuntimeStatus.statuses() ++ [:available])

      assert Enum.sort(Row.statuses()) == Enum.sort(minted)

      for status <- Row.statuses() do
        sentence = Row.check_sentence(status)

        assert String.ends_with?(sentence, "."), "#{status} has no sentence"
      end
    end

    test "every verb a row publishes is in the published vocabulary", %{home: home} do
      install_remote(home)
      {:ok, %{"plugins" => rows}} = Plugins.list()

      published = rows |> Enum.flat_map(& &1["verbs"]) |> Enum.uniq()
      leading = rows |> Enum.map(& &1["primary_verb"]) |> Enum.reject(&is_nil/1) |> Enum.uniq()

      assert published != []
      assert Enum.all?(published, &(&1 in Row.verbs()))
      assert Enum.all?(leading, &(&1 in Row.verbs()))
    end

    test "the leading verb is the first of the row's own verbs" do
      {:ok, %{"plugins" => rows}} = Plugins.list()

      for row <- rows, verb = row["primary_verb"], not is_nil(verb) do
        assert List.first(row["verbs"]) == verb
      end
    end
  end

  # A grant the provider refused to renew because the saved sign-in client was
  # refused keeps the published `reauthorization_required` status. What changes
  # is the words and the lead: signing in again with the same client would be
  # refused again, so the row leads with the client and keeps the sign-in one
  # button away.
  describe "a refused sign-in client" do
    setup do
      Application.put_env(:fermix_core, :plugins, enabled: [@bundled])

      Application.put_env(:fermix_core, :oauth, %{
        "google" => [client_id: "123.apps.googleusercontent.com", client_secret: "stale"]
      })

      :ok
    end

    defp store_grant(status, account \\ %{email: "owner@example.com"}) do
      {:ok, plugin} = PluginRegistry.find(@bundled)

      :ok =
        AuthStore.write(PluginConfig.auth_profile(plugin), %{
          auth_mode: "oauth2",
          provider: "google",
          account: account,
          granted_scopes: [],
          tokens: %{access_token: "AT", refresh_token: "RT"},
          expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
          last_refresh: nil,
          status: status
        })
    end

    # GitHub, Notion and X name an account by its handle or not at all, so an
    # email is no measure of whether a sign-in is stored.
    test "a sign-in stored without an email is a credential, and can be forgotten" do
      store_grant("ready", nil)
      {:ok, %{"plugins" => rows}} = Plugins.list()
      connected = row(rows, @bundled)

      assert connected["status"] == "ready"
      assert connected["account_label"] == nil
      assert connected["credential_present"] == true
      assert "Disconnect" in connected["verbs"]
    end

    test "names the refusal and leads with the sign-in client" do
      store_grant("client_rejected")
      {:ok, %{"plugins" => rows}} = Plugins.list()
      refused = row(rows, @bundled)

      assert refused["status"] == "reauthorization_required"
      assert refused["status_sentence"] == ClientRejection.grant_sentence("google")
      assert refused["primary_verb"] == "Set up the sign-in client"
      assert refused["primary_action"] == "set_up_client"
      assert List.first(refused["verbs"]) == "Set up the sign-in client"

      index = Enum.find_index(refused["verbs"], &(&1 == "Sign in again"))
      assert is_integer(index), "Sign in again was taken off a refused-client row"
      assert Enum.at(refused["actions"], index) == "sign_in"
    end

    test "a grant that merely expired keeps its own words and lead" do
      store_grant("reauthorization_required")
      {:ok, %{"plugins" => rows}} = Plugins.list()
      expired = row(rows, @bundled)

      assert expired["status"] == "reauthorization_required"
      assert expired["status_sentence"] == "The sign-in expired and needs renewing."
      assert expired["primary_verb"] == "Sign in again"
      refute "Set up the sign-in client" in expired["verbs"]
    end

    # "Check again" sits on the same row, so its refusal must not undo the
    # row's diagnosis by calling the refused client an expired sign-in.
    test "a check on it is refused with the same cause" do
      store_grant("client_rejected")
      check = fn _name, _opts -> {:error, {:not_ready, :reauthorization_required}} end

      assert {:ok, view} = Plugins.check_start(@bundled, jobs: jobs(), check: check)

      finished = await(view, jobs())
      assert finished["failure"]["code"] == "refused"

      assert finished["failure"]["sentence"] ==
               "The check needs a plugin that is ready. " <>
                 ClientRejection.grant_sentence("google")
    end

    test "a check on a grant that merely expired keeps the expired words" do
      store_grant("reauthorization_required")
      check = fn _name, _opts -> {:error, {:not_ready, :reauthorization_required}} end

      assert {:ok, view} = Plugins.check_start(@bundled, jobs: jobs(), check: check)

      assert await(view, jobs())["failure"]["sentence"] ==
               "The check needs a plugin that is ready. The sign-in expired and needs renewing."
    end
  end

  describe "enable/2 and disable/2" do
    test "turning one on answers with its row and persists", %{home: home} do
      assert {:ok, %{"plugin" => enabled}} = Plugins.enable(@bundled)

      assert enabled["enabled"] == true
      assert enabled["name"] == @bundled
      assert File.read!(Path.join(home, "config.toml")) =~ "[fermix_core.plugins]"

      assert {:ok, %{"plugin" => disabled}} = Plugins.disable(@bundled)
      assert disabled["enabled"] == false
      assert disabled["status_sentence"] == "Installed and turned off."
    end

    test "a name this daemon has never heard of is refused with a sentence" do
      assert {:error, {:invalid_params, "name", sentence}} = Plugins.enable("nope")
      assert sentence == "This daemon has no plugin by that name."
    end

    # A catalog name is not a typo: the operator picked it off the very list
    # this daemon published, so "no plugin by that name" sends them hunting for
    # a misspelling instead of pressing Install.
    test "a name the catalog carries but nothing has installed says to install it" do
      catalog_only = catalog_only_name()

      for verb <- [&Plugins.enable/1, &Plugins.disable/1, &Plugins.disconnect/1] do
        assert {:error, {:invalid_params, "name", sentence}} = verb.(catalog_only)
        assert sentence == "Install this plugin before using it."
      end
    end
  end

  describe "disconnect/2" do
    test "an OAuth plugin forgets its session and answers with the row" do
      logout = fn name ->
        send(self(), {:logged_out, name})
        :ok
      end

      assert {:ok, %{"plugin" => row}} = Plugins.disconnect(@bundled, logout: logout)
      assert_received {:logged_out, @bundled}
      assert row["credential_present"] == false
    end

    test "a plugin holding no credential says so rather than reporting a forget", %{home: home} do
      install_configurable(home)

      assert {:error, {:invalid_params, "name", sentence}} = Plugins.disconnect(@configurable)
      assert sentence == "This plugin holds no credential to forget."
    end
  end

  describe "setting_set/4" do
    test "writes one manifest-declared setting and republishes it on the row", %{home: home} do
      install_configurable(home)

      assert {:ok, %{"plugin" => row}} =
               Plugins.setting_set(@configurable, "DEMO_FOLDER", "/tmp/notes")

      assert row["settings"] == [
               %{
                 "key" => "DEMO_FOLDER",
                 "label" => "Folder to read",
                 "value" => "/tmp/notes",
                 "required" => true,
                 "kind" => "text"
               },
               %{
                 "key" => "DEMO_WAKE",
                 "label" => "Allow waking",
                 "value" => nil,
                 "required" => false,
                 "kind" => "boolean"
               }
             ]
    end

    # The kind is what tells the app to draw a switch rather than a text field,
    # so it is published per entry beside the value it describes.
    test "a boolean setting writes its word and republishes its kind", %{home: home} do
      install_configurable(home)

      assert {:ok, %{"plugin" => row}} = Plugins.setting_set(@configurable, "DEMO_WAKE", "true")

      assert %{"key" => "DEMO_WAKE", "value" => "true", "kind" => "boolean"} =
               Enum.find(row["settings"], &(&1["key"] == "DEMO_WAKE"))
    end

    test "a boolean setting refuses a value that is not one of its two words", %{home: home} do
      install_configurable(home)

      assert {:error, {:invalid_params, "value", sentence}} =
               Plugins.setting_set(@configurable, "DEMO_WAKE", "yes")

      assert sentence == "This setting is a switch: send true or false."
      assert PluginConfig.plugin_settings(@configurable) == %{}
    end

    test "a key the manifest does not declare is refused", %{home: home} do
      install_configurable(home)

      assert {:error, {:invalid_params, "key", sentence}} =
               Plugins.setting_set(@configurable, "DEMO_OTHER", "x")

      assert sentence == "This plugin declares no setting by that name."
    end

    test "a value that is not text is refused before any write", %{home: home} do
      install_configurable(home)

      assert {:error, {:invalid_params, "value", sentence}} =
               Plugins.setting_set(@configurable, "DEMO_FOLDER", 5)

      assert sentence == "A plugin setting is text, and cannot be empty."
      assert PluginConfig.plugin_settings(@configurable) == %{}
    end
  end

  # --- M40 §3.2: a tool gated on one manifest-declared setting -------------
  #
  # The write verb already reloads the runtime, so the gated tool must appear
  # and disappear without a daemon restart. Asserted against the live registry
  # the daemon itself reloads, because that is the set the agent reads.
  describe "setting_set/4 on a tool-gating setting" do
    test "turning it on advertises the gated tool and turning it off withdraws it", %{home: home} do
      install_gated(home)
      assert {:ok, _row} = Plugins.enable(@gated)

      assert {:ok, _read} = CapabilityRegistry.find(CapabilityRegistry, "gatedemo_read")
      assert :error = CapabilityRegistry.find(CapabilityRegistry, "gatedemo_wake")

      assert {:ok, %{"plugin" => row}} = Plugins.setting_set(@gated, "ALLOW_WAKE", "true")
      assert %{"key" => "ALLOW_WAKE", "value" => "true"} = hd(row["settings"])
      assert {:ok, _wake} = CapabilityRegistry.find(CapabilityRegistry, "gatedemo_wake")

      assert {:ok, _row} = Plugins.setting_set(@gated, "ALLOW_WAKE", "false")
      assert :error = CapabilityRegistry.find(CapabilityRegistry, "gatedemo_wake")

      # Leave the live registry the way this module's other write verbs do.
      assert {:ok, _row} = Plugins.disable(@gated)
      assert :error = CapabilityRegistry.find(CapabilityRegistry, "gatedemo_read")
    end
  end

  # --- M8 §9.3: the local RUNTIME gated on one manifest-declared setting ----
  #
  # The tool gate above decides what is advertised; this one decides whether the
  # plugin's helper process exists at all. Asserted against the desired server
  # list `MCP.Supervisor.reload/2` consumes, because that is what the write verb
  # actually changes. The vendored binary sits under a test-only target, so the
  # daemon's own reload (which probes the real host target) materializes nothing
  # and `mix test` never spawns a child.
  describe "setting_set/4 on a runtime-gating setting" do
    test "turning it on materializes the helper child and turning it off drops it", %{
      home: home
    } do
      install_runtime_gated(home)
      assert {:ok, _row} = Plugins.enable(@runtime_gated)

      assert {:ok, []} = McpSource.server_specs(probe: [target: @runtime_target])

      assert {:ok, %{"plugin" => row}} =
               Plugins.setting_set(@runtime_gated, "ALLOW_HELPER", "true")

      assert %{"key" => "ALLOW_HELPER", "value" => "true"} = hd(row["settings"])

      assert {:ok, [spec]} = McpSource.server_specs(probe: [target: @runtime_target])
      assert spec.source_id == {:plugin, @runtime_gated}

      assert {:ok, _row} = Plugins.setting_set(@runtime_gated, "ALLOW_HELPER", "false")
      assert {:ok, []} = McpSource.server_specs(probe: [target: @runtime_target])

      assert {:ok, _row} = Plugins.disable(@runtime_gated)
    end
  end

  # --- a host runtime the probe refused ------------------------------------
  #
  # A Homebrew node whose shared library moved under it crashed on `--version`,
  # and the row said the runtime was "not on this Mac": the owner was sent to
  # install a node they already had. One rung, three refusals, three fixes, so
  # the row names the one the probe met.
  describe "a plugin whose host runtime the probe refused" do
    setup do
      install_host_runtime_plugin()
      Application.put_env(:fermix_core, :plugins, enabled: [@host_runtime], entries: %{})
      :ok
    end

    test "names the runtime that is there and fails its version check" do
      probe = [
        find_executable: fn "node" -> "/opt/homebrew/bin/node" end,
        version_fetch: fn _path -> {:error, {:version_probe_failed, 134, ""}} end
      ]

      row = host_runtime_row(probe)

      assert row["status"] == "missing_host_runtime"

      assert row["status_sentence"] ==
               "Turned on, but `/opt/homebrew/bin/node` failed its version check."

      assert row["primary_verb"] == nil
    end

    test "names the runtime that is there and too old" do
      probe = [
        find_executable: fn "node" -> "/usr/local/bin/node" end,
        version_fetch: fn _path -> {:ok, "v18.19.0\n"} end
      ]

      row = host_runtime_row(probe)

      assert row["status"] == "missing_host_runtime"

      assert row["status_sentence"] ==
               "Turned on, but `/usr/local/bin/node` is older than it needs."
    end

    test "says a runtime the daemon cannot find is not on this Mac" do
      probe = [
        find_executable: fn "node" -> nil end,
        version_fetch: fn _path -> flunk("a runtime that is not there has no version") end
      ]

      row = host_runtime_row(probe)

      assert row["status"] == "missing_host_runtime"
      assert row["status_sentence"] == "Turned on, but the runtime it needs is not on this Mac."
    end
  end

  # --- a plugin's own helper program ---------------------------------------
  #
  # An Obsidian helper whose vault folder was gone exited at every start, and
  # its row went on saying "Ready to use." The live table holds what became of
  # the program, in the program's own words.
  describe "a plugin whose helper program ended" do
    setup %{home: home} do
      install_runtime_gated(home)
      helper_wanted("true")
    end

    test "says what the program said last" do
      row = helper_row(ended(:exited, ["starting", "no folder at /tmp/gone"]))

      assert row["status"] == "remote_unreachable"

      assert row["status_sentence"] ==
               "Turned on, but its helper program stopped. " <>
                 "The last thing it said: no folder at /tmp/gone"
    end

    test "says only that it stopped when the program said nothing" do
      assert helper_row(ended(:exited, []))["status_sentence"] ==
               "Turned on, but its helper program stopped."
    end

    test "tells one that never answered from one that could not be started" do
      assert helper_row(ended(:retries_exhausted, []))["status_sentence"] ==
               "Turned on, but its helper program did not answer."

      not_started = "Turned on, but Fermix could not start its helper program."
      assert helper_row(ended(:spawn_failed, []))["status_sentence"] == not_started

      refused = %{status: :invalid_remote_config, detail: :env_unavailable, stderr_tail: []}
      assert helper_row(refused)["status_sentence"] == not_started
    end

    test "is ready once the program is" do
      assert helper_row(%{status: :ready, detail: nil, stderr_tail: []})["status"] == "ready"
    end

    # The daemon holds an entry for every helper it started: none for one it
    # wants says the start itself failed. A caller without the daemon's table
    # knows nothing either way.
    test "says so when the daemon never started it" do
      row = fn entries, serving? ->
        table = [runtime_entries: fn -> entries end, serving?: fn -> serving? end]
        {:ok, %{"plugins" => rows}} = Plugins.list([probe: [target: @runtime_target]] ++ table)
        row(rows, @runtime_gated)
      end

      assert row.(%{}, true)["status_sentence"] ==
               "Turned on, but Fermix could not start its helper program."

      assert row.(%{}, true)["primary_verb"] == "Check again"
      assert row.(nil, true)["status"] == "ready"
      # An engine that runs no servers started none of them on purpose.
      assert row.(%{}, false)["status"] == "ready"
    end

    # Fermix does not run the helper with its switch off, so what the table last
    # held of it is about a program nobody asked for.
    test "says nothing of it while the plugin's own switch is off" do
      helper_wanted("false")

      assert helper_row(ended(:exited, ["no folder at /tmp/gone"]))["status"] == "ready"
    end
  end

  # --- "Check again" on what the daemon runs --------------------------------
  #
  # The one button a stopped helper's row leads with. A check that only read the
  # helper's last end back would leave the owner who put the folder right
  # nothing to press, so it starts the helper again and waits for how that goes.
  describe "a check of a plugin's helper program" do
    setup %{home: home} do
      install_runtime_gated(home)
      helper_wanted("true")
      start_supervised!({RuntimeStatus, name: @helper_status})
      true = NamedTest.register!(@helper_test)
      :ok
    end

    test "starts one that stopped again, and waits for it" do
      _generation = helper_entry(:exited, ["no folder at /tmp/gone"])
      script_helper([:connecting])

      {:ok, view} = Plugins.check_start(@runtime_gated, helper_check())

      assert_receive {:helper_started, {:plugin, @runtime_gated}, generation}, @arrival_ms
      :ok = helper_put(generation, :ready)

      assert %{"status" => "completed", "result" => %{"status" => "ready"}} = await(view, jobs())
    end

    test "that stopped again answers with what this one said" do
      _generation = helper_entry(:exited, ["no folder at /tmp/gone"])
      script_helper([{:exited, ["still no folder"]}])

      {:ok, view} = Plugins.check_start(@runtime_gated, helper_check())

      assert %{"failure" => failure} = await(view, jobs())

      assert failure == %{
               "code" => "unavailable",
               "sentence" =>
                 "Turned on, but its helper program stopped. " <>
                   "The last thing it said: still no folder"
             }

      # The app shows a sentence it reads in both places once.
      {:ok, entry} = RuntimeStatus.fetch(@helper_status, {:plugin, @runtime_gated})
      assert failure["sentence"] == helper_row(entry)["status_sentence"]
    end

    test "leaves one that runs alone" do
      generation = helper_entry(:connecting)
      :ok = helper_put(generation, :ready)
      script_helper([], alive?: true)

      {:ok, view} = Plugins.check_start(@runtime_gated, helper_check())

      assert %{"status" => "completed"} = await(view, jobs())
      refute_received {:helper_started, _source, _generation}
    end

    # Its subtree starts a helper that exited again by itself, and each start is
    # a generation of its own: the check answers for the one that came up.
    test "waits for the start that follows an exit" do
      _generation = helper_entry(:exited, [])
      script_helper([{:exited, ["the vault is not mounted yet"]}], alive?: true)

      {:ok, view} = Plugins.check_start(@runtime_gated, helper_check())
      assert_receive {:helper_started, _source, _generation}, @arrival_ms

      next = helper_entry(:connecting)
      :ok = helper_put(next, :ready)
      assert %{"status" => "completed"} = await(view, jobs())
    end

    test "answers with the end once nothing starts it again" do
      _generation = helper_entry(:exited, [])
      script_helper([{:exited, ["still no folder"]}], alive?: true)

      {:ok, view} = Plugins.check_start(@runtime_gated, helper_check())
      assert_receive {:helper_started, _source, _generation}, @arrival_ms
      :ok = Agent.update(@helper_script, &%{&1 | alive?: false})

      assert await(view, jobs())["failure"]["sentence"] =~ "still no folder"
    end

    test "follows one that was started again while it waited" do
      _generation = helper_entry(:exited, [])
      script_helper([:connecting])

      {:ok, view} = Plugins.check_start(@runtime_gated, helper_check())
      assert_receive {:helper_started, _source, _generation}, @arrival_ms

      # A new owner releases the check's wait on the start it knows of.
      next = helper_entry(:connecting)
      :ok = helper_put(next, :ready)
      assert %{"status" => "completed"} = await(view, jobs())
    end

    test "says so when it is still starting once the check has waited" do
      _generation = helper_entry(:exited, [])
      script_helper([:connecting])

      {:ok, view} = Plugins.check_start(@runtime_gated, helper_check(connection_wait_ms: 50))

      assert await(view, jobs())["failure"]["sentence"] == "It is still starting."
    end

    # Fermix stops the program of a plugin that is turned off, which its table
    # holds as an end like another: it is not the program that failed.
    test "says so when the plugin was turned off while it waited" do
      _generation = helper_entry(:exited, [])
      script_helper([:connecting])

      {:ok, view} = Plugins.check_start(@runtime_gated, helper_check(next_start_ms: 1))
      assert_receive {:helper_started, _source, _generation}, @arrival_ms
      helper_wanted("true", [])
      :ok = stopped_by_fermix()

      assert await(view, jobs())["failure"]["sentence"] == "It was turned off during the check."
    end

    # A changed setting stops the program, and what should start it again did
    # not: the plugin is on, so the check says what its row says.
    test "does not call a plugin that is on turned off", %{} do
      _generation = helper_entry(:exited, [])
      script_helper([:connecting])

      {:ok, view} = Plugins.check_start(@runtime_gated, helper_check(next_start_ms: 1))
      assert_receive {:helper_started, _source, _generation}, @arrival_ms
      :ok = stopped_by_fermix()

      sentence = await(view, jobs())["failure"]["sentence"]
      assert sentence == "Turned on, but its helper program stopped."
      {:ok, entry} = RuntimeStatus.fetch(@helper_status, {:plugin, @runtime_gated})
      assert sentence == helper_row(entry)["status_sentence"]
    end

    test "waits for the program a changed setting starts in its place" do
      _generation = helper_entry(:exited, [])
      script_helper([:connecting])

      {:ok, view} = Plugins.check_start(@runtime_gated, helper_check())
      assert_receive {:helper_started, _source, _generation}, @arrival_ms
      :ok = stopped_by_fermix()
      next = helper_entry(:connecting)
      :ok = helper_put(next, :ready)

      assert %{"status" => "completed"} = await(view, jobs())
    end

    test "says so when the plugin was turned off before it could start" do
      script_helper([{:error, :not_desired}])

      check = fn _name, _opts ->
        helper_wanted("true", [])
        {:ok, %{status: :ready, live_probe?: false}}
      end

      {:ok, view} = Plugins.check_start(@runtime_gated, helper_check(check: check))

      assert await(view, jobs())["failure"]["sentence"] == "It was turned off during the check."
    end

    test "says so when it could not be started at all" do
      for reason <- [:busy, :not_desired] do
        script = script_helper([{:error, reason}])

        log =
          capture_log(fn ->
            {:ok, view} = Plugins.check_start(@runtime_gated, helper_check())

            assert await(view, jobs())["failure"]["sentence"] ==
                     "Fermix could not start it. See the daemon log."
          end)

        assert log =~ Atom.to_string(reason)
        :ok = Agent.stop(script)
      end
    end

    # What a page that drew a helper as connecting waits on.
    test "is waited for until its start ends, and no longer than asked" do
      wait = &Connection.await_start(@runtime_gated, &1, runtime_status: @helper_status)
      assert wait.(@arrival_ms) == :settled

      generation = helper_entry(:connecting)
      assert wait.(1) == :connecting

      waiter = Task.async(fn -> wait.(@arrival_ms) end)
      :ok = helper_put(generation, :ready)
      assert Task.await(waiter, @arrival_ms) == :settled
    end

    test "has nothing to look at on an engine that runs no servers" do
      script_helper([{:error, :not_serving}])
      {:ok, view} = Plugins.check_start(@runtime_gated, helper_check())
      assert %{"status" => "completed"} = await(view, jobs())
    end

    # The same key would be refused again, and one that is sent again and again
    # is how an account gets locked.
    test "does not send a refused key again" do
      generation = helper_entry(:connecting)
      :ok = helper_put(generation, :reauthorization_required)
      script_helper([])

      {:ok, view} = Plugins.check_start(@runtime_gated, helper_check())

      sentence = await(view, jobs())["failure"]["sentence"]
      refute_received {:helper_started, _source, _generation}
      {:ok, entry} = RuntimeStatus.fetch(@helper_status, {:plugin, @runtime_gated})
      assert sentence == helper_row(entry)["status_sentence"]
    end

    test "gives a service that asked for fewer requests its minute" do
      generation = helper_entry(:connecting)
      source = {:plugin, @runtime_gated}

      :ok =
        RuntimeStatus.put(@helper_status, source, generation, :remote_unreachable, :rate_limited)

      {:ok, %{updated_at: at}} = RuntimeStatus.fetch(@helper_status, source)
      script_helper([:connecting])

      {:ok, view} =
        Plugins.check_start(@runtime_gated, helper_check(clock: fn -> at + 59_999 end))

      assert %{"status" => "failed"} = await(view, jobs())
      refute_received {:helper_started, _source, _generation}

      {:ok, view} =
        Plugins.check_start(@runtime_gated, helper_check(clock: fn -> at + 60_000 end))

      assert_receive {:helper_started, _source, next}, @arrival_ms
      :ok = helper_put(next, :ready)
      assert %{"status" => "completed"} = await(view, jobs())
    end

    test "starts nothing while the plugin's own switch is off" do
      helper_wanted("false")
      script_helper([])

      {:ok, view} = Plugins.check_start(@runtime_gated, helper_check())

      assert %{"status" => "completed"} = await(view, jobs())
      refute_received {:helper_started, _source, _generation}
    end
  end

  test "a check of a plugin that is not installed says so" do
    {:ok, view} = Plugins.check_start("nosuchplugin", jobs: jobs())

    assert %{"code" => "refused", "sentence" => "No installed plugin has that name."} =
             await(view, jobs())["failure"]
  end

  describe "oauth_client_set/5" do
    test "refuses until the client secret has been stored" do
      assert {:error, {:invalid_params, "provider", sentence}} =
               Plugins.oauth_client_set("google", "123.apps.googleusercontent.com", 1455, nil)

      assert sentence == "Add this provider's client secret first."
    end

    test "refuses while the store cannot give the client secret back" do
      Application.put_env(:fermix_core, :oauth, %{"google" => [client_secret: "@keyring"]})

      assert {:error, {:invalid_params, "provider", sentence}} =
               Plugins.oauth_client_set("google", "123.apps.googleusercontent.com", 1455, nil)

      assert sentence == "Add this provider's client secret first."
    end

    # The client secret arrives only through `secret.set`, and the one writer
    # replaces the provider block whole: a call that does not carry it forward
    # erases the credential it is not allowed to send.
    test "carries the stored client secret through the write" do
      Application.put_env(:fermix_core, :oauth, %{"google" => [client_secret: "kept"]})

      assert {:ok, %{"oauth_client" => client}} =
               Plugins.oauth_client_set("google", "123.apps.googleusercontent.com", 1455, nil)

      assert client == %{
               "provider" => "google",
               "label" => "Google",
               "configured" => true,
               "redirect_port" => 1455,
               "client_id" => "123.apps.googleusercontent.com",
               "secret_present" => true,
               "region" => nil,
               "regions" => []
             }

      stored = Application.get_env(:fermix_core, :oauth)["google"]
      assert Keyword.get(stored, :client_secret) == "kept"
      assert Keyword.get(stored, :client_id) == "123.apps.googleusercontent.com"
    end

    test "an absent redirect port clears the override" do
      Application.put_env(:fermix_core, :oauth, %{
        "google" => [client_secret: "kept", redirect_port: 4321]
      })

      assert {:ok, %{"oauth_client" => client}} =
               Plugins.oauth_client_set("google", "123.apps.googleusercontent.com", nil, nil)

      assert client["redirect_port"] == nil
    end

    # The app's own order: the sheet stores the secret through `secret.set` and
    # then registers the client. The second call must find the first call's
    # value, or the client is written without the credential it needs.
    test "follows the secret that secret.set stored" do
      assert {:ok, _view} = Secrets.set("oauth_client:google", "client-secret")

      assert {:ok, %{"oauth_client" => client}} =
               Plugins.oauth_client_set("google", "123.apps.googleusercontent.com", 1455, nil)

      assert client["configured"] == true

      {:ok, %{"oauth_clients" => clients}} = Plugins.list()
      assert Enum.find(clients, &(&1["provider"] == "google"))["configured"] == true
      assert Keyword.get(PluginConfig.oauth_provider("google"), :client_secret) == "client-secret"
    end

    test "a provider no plugin signs in through is refused" do
      assert {:error, {:invalid_params, "provider", sentence}} =
               Plugins.oauth_client_set("linear", "id", nil, nil)

      assert sentence == "No plugin on this Mac signs in through that."
    end
  end

  # A regional provider's account lives in one region and refuses every call
  # from another, so the region is chosen before connecting rather than
  # discovered by the first tool call. It is part of the sign-in client because
  # it is what the token exchange sends as its audience.
  describe "a regional sign-in client" do
    setup %{home: home} do
      install_regional(home)
      PluginConfig.enable(@regional)
      :ok
    end

    test "publishes the regions the daemon offers, and no chosen one yet" do
      {:ok, %{"oauth_clients" => clients}} = Plugins.list()
      tesla = Enum.find(clients, &(&1["provider"] == "tesla"))

      assert tesla["region"] == nil

      assert tesla["regions"] == [
               %{"id" => "na", "label" => "North America and Asia-Pacific"},
               %{"id" => "eu", "label" => "Europe, Middle East and Africa"}
             ]
    end

    test "publishes the chosen region once it is stored" do
      Application.put_env(:fermix_core, :oauth, %{
        "tesla" => [client_id: "tid", client_secret: "s", region: "eu"]
      })

      {:ok, %{"oauth_clients" => clients}} = Plugins.list()
      tesla = Enum.find(clients, &(&1["provider"] == "tesla"))

      assert tesla["region"] == "eu"
      assert tesla["configured"] == true
    end

    test "a provider with one region offers none to choose" do
      {:ok, %{"oauth_clients" => clients}} = Plugins.list()
      google = Enum.find(clients, &(&1["provider"] == "google"))

      assert google["region"] == nil
      assert google["regions"] == []
    end

    test "a client saved without a region is refused, naming the field" do
      Application.put_env(:fermix_core, :oauth, %{"tesla" => [client_secret: "kept"]})

      assert {:error, {:invalid_params, "region", sentence}} =
               Plugins.oauth_client_set("tesla", "tesla-client-id", nil, nil)

      assert sentence == "Choose the account's region for this sign-in client."
      refute Keyword.has_key?(PluginConfig.oauth_provider("tesla"), :client_id)
    end

    test "a region this provider does not offer is refused, naming the field" do
      Application.put_env(:fermix_core, :oauth, %{"tesla" => [client_secret: "kept"]})

      assert {:error, {:invalid_params, "region", sentence}} =
               Plugins.oauth_client_set("tesla", "tesla-client-id", nil, "cn")

      assert sentence == "That is not a region this provider offers."
    end

    # The daemon publishes an empty region list for these, so a region on the
    # call is a client sending something this row never offered.
    test "a region sent for a provider that offers none is refused" do
      Application.put_env(:fermix_core, :oauth, %{"google" => [client_secret: "kept"]})

      assert {:error, {:invalid_params, "region", sentence}} =
               Plugins.oauth_client_set("google", "123.apps.googleusercontent.com", nil, "eu")

      assert sentence == "This provider signs in to one region, so there is no region to choose."
    end

    test "a chosen region is persisted and echoed on the client row" do
      Application.put_env(:fermix_core, :oauth, %{"tesla" => [client_secret: "kept"]})

      assert {:ok, %{"oauth_client" => client}} =
               Plugins.oauth_client_set("tesla", "tesla-client-id", 1461, "eu")

      assert client["region"] == "eu"
      assert client["configured"] == true
      assert client["redirect_port"] == 1461

      stored = PluginConfig.oauth_provider("tesla")
      assert Keyword.get(stored, :region) == "eu"
      assert Keyword.get(stored, :client_secret) == "kept"
    end

    # The one writer replaces the provider block whole, so every field this call
    # does not carry has to be carried through or it is erased. The registered
    # callback is one of them, and erasing it breaks the sign-in silently.
    test "carries the stored redirect URI through the write" do
      Application.put_env(:fermix_core, :oauth, %{
        "tesla" => [
          client_secret: "kept",
          region: "na",
          redirect_uri: "https://example.test/tesla/callback"
        ]
      })

      assert {:ok, _client} = Plugins.oauth_client_set("tesla", "tesla-client-id", nil, "eu")

      stored = PluginConfig.oauth_provider("tesla")
      assert Keyword.get(stored, :redirect_uri) == "https://example.test/tesla/callback"
      assert Keyword.get(stored, :region) == "eu"
    end
  end

  # A grant minted for a region the account is not in is real, unexpired, and
  # refused by the provider on every call. The row leads with the region on the
  # sign-in client, not with a sign-in the provider will answer the same way.
  describe "a row for a grant in the wrong region" do
    setup %{home: home} do
      install_regional(home)
      PluginConfig.enable(@regional)

      Application.put_env(:fermix_core, :oauth, %{
        "tesla" => [client_id: "tid", client_secret: "s", region: "na"]
      })

      :ok
    end

    test "names the account's own region and leads with the client" do
      store_regional_grant(region: "na", region_actual: "eu")

      {:ok, %{"plugins" => rows}} = Plugins.list()
      row = row(rows, @regional)

      assert row["status"] == "wrong_region"

      assert row["status_sentence"] ==
               "The account belongs to the Europe, Middle East and Africa region. " <>
                 "Choose it for the sign-in client and sign in again."

      assert row["primary_verb"] == "Set up the sign-in client"
      assert row["primary_action"] == "set_up_client"
      assert "Sign in again" in row["verbs"]
      assert Enum.all?(row["verbs"], &(&1 in Row.verbs()))
    end

    test "words the mismatch without a region when the provider named none" do
      store_regional_grant(region: "na")

      {:ok, %{"plugins" => rows}} = Plugins.list()
      row = row(rows, @regional)

      assert row["status"] == "wrong_region"

      assert row["status_sentence"] ==
               "The account is in a different region from the sign-in client. " <>
                 "Choose the account's region and sign in again."

      assert row["primary_verb"] == "Set up the sign-in client"
    end

    test "a health check refuses it in the row's own words" do
      store_regional_grant(region: "na", region_actual: "eu")
      check = fn _name, _opts -> {:error, {:not_ready, :wrong_region}} end

      assert {:ok, view} = Plugins.check_start(@regional, jobs: jobs(), check: check)

      finished = await(view, jobs())
      assert finished["failure"]["code"] == "refused"

      assert finished["failure"]["sentence"] =~
               "The account belongs to the Europe, Middle East and Africa region."
    end
  end

  describe "install_start/2" do
    test "publishes its own kind, phase and budget, and finishes with the name" do
      parent = self()

      install = fn name, _opts ->
        send(parent, {:installing, name})
        {:ok, :installed}
      end

      assert {:ok, view} = Plugins.install_start("notion", jobs: jobs(), install: install)

      assert view["kind"] == "plugin_install"
      assert view["budget_ms"] == 600_000
      assert_received {:installing, "notion"}
      assert %{"status" => "completed", "phase" => nil} = await(view, jobs())
    end

    # A plugin that is on already, which a move brought, has no switch left to
    # put it to use: the install does.
    test "puts what it installed to use, and nothing it could not install" do
      parent = self()
      installed = fn name -> send(parent, {:put_to_use, name}) && :ok end
      start = &Plugins.install_start("notion", jobs: jobs(), installed: installed, install: &1)

      {:ok, view} = start.(fn _name, _opts -> {:error, :lock_unavailable} end)
      assert %{"status" => "failed"} = await(view, jobs())
      refute_received {:put_to_use, _name}

      {:ok, view} = start.(fn _name, _opts -> {:ok, :installed} end)
      assert %{"status" => "completed"} = await(view, jobs())
      assert_received {:put_to_use, "notion"}
    end

    test "a refused install carries the installer's own words, never an exit code" do
      install = fn _name, _opts -> {:error, {:bundled_plugin, "notion"}} end

      assert {:ok, view} = Plugins.install_start("notion", jobs: jobs(), install: install)

      finished = await(view, jobs())
      assert finished["status"] == "failed"

      assert finished["failure"]["sentence"] ==
               "This plugin ships inside Fermix and is already installed."
    end

    # The one refusal the design wrote a sentence for. `Installer.run_install/2`
    # answers `{:verification_failed, reason}`; a clause spelled `verify_failed`
    # never matched it, so a signature refusal reached the operator as an
    # inspected tuple instead.
    test "a signature refusal reads as the sentence written for it" do
      install = fn _name, _opts ->
        {:error, {:verification_failed, {:verification_denied, {"notion", "1.2.0"}}}}
      end

      assert {:ok, view} = Plugins.install_start("notion", jobs: jobs(), install: install)
      finished = await(view, jobs())

      assert finished["failure"]["sentence"] ==
               "The download did not match the signature it was published with."
    end

    # A check that never ran says nothing about the download, so it must not
    # read as one that failed.
    test "a signature that could not be checked is not called a wrong one" do
      for {reason, sentence} <- [
            {:cosign_not_installed,
             "Fermix could not check the download's signature: it needs `cosign` for that, " <>
               "and it is not on the daemon's PATH."},
            {{:cosign_timeout, 30_000},
             "Fermix could not check the download's signature in time. Try again."},
            {{:cosign_failed, -1, ":enoent"},
             "Fermix could not run `cosign` to check the download's signature. See the daemon log."}
          ] do
        install = fn _name, _opts -> {:error, {:verification_failed, reason}} end

        assert {:ok, view} = Plugins.install_start("notion", jobs: jobs(), install: install)
        assert await(view, jobs())["failure"]["sentence"] == sentence
      end
    end

    # M85 §04: Fermix keeps the checklist name for its own list tools.
    test "a plugin named for the list tools is refused in the registry's own sentence" do
      install = fn _name, _opts -> {:error, {:reserved_name, "checklist_pro"}} end

      assert {:ok, view} = Plugins.install_start("checklist_pro", jobs: jobs(), install: install)

      assert await(view, jobs())["failure"]["sentence"] ==
               "checklist is a name Fermix keeps for its own list tools. Rename the plugin to " <>
                 "install it."
    end

    test "a store lock held by another operation says so" do
      install = fn _name, _opts -> {:error, :lock_unavailable} end

      assert {:ok, view} = Plugins.install_start("notion", jobs: jobs(), install: install)

      assert await(view, jobs())["failure"]["sentence"] ==
               "Another plugin operation is using the plugin store."
    end

    test "a staged tree that vanished says so" do
      install = fn _name, _opts -> {:error, {:tree_missing, "/Users/example/.fermix/plugins"}} end

      assert {:ok, view} = Plugins.install_start("notion", jobs: jobs(), install: install)

      assert await(view, jobs())["failure"]["sentence"] ==
               "The downloaded files were gone before they could be checked."
    end

    # The residue. A reason with no sentence of its own carries the operator's
    # own paths, so the published sentence is fixed and the term goes to the
    # daemon log rather than to the wire and the job bookend.
    test "an unnamed failure publishes a fixed sentence and logs the term" do
      install = fn _name, _opts ->
        {:error, {:store_write_failed, "/Users/example/.fermix/plugins/notion"}}
      end

      log =
        capture_log(fn ->
          assert {:ok, view} = Plugins.install_start("notion", jobs: jobs(), install: install)

          assert await(view, jobs())["failure"]["sentence"] ==
                   "The install did not finish. See the daemon log."
        end)

      assert log =~ "store_write_failed"
      assert log =~ "/Users/example/.fermix/plugins/notion"
    end

    test "one install per plugin at a time" do
      install = fn _name, _opts ->
        Process.sleep(100)
        {:ok, :installed}
      end

      assert {:ok, _view} = Plugins.install_start("notion", jobs: jobs(), install: install)

      assert {:error, {:busy, "plugin_install"}} =
               Plugins.install_start("notion", jobs: jobs(), install: install)
    end
  end

  describe "check_start/2" do
    test "reports the probe it ran" do
      parent = self()

      check = fn name, opts ->
        send(parent, {:checked, name, opts})
        {:ok, %{status: :ready, live_probe?: true}}
      end

      assert {:ok, view} = Plugins.check_start(@bundled, jobs: jobs(), check: check)

      assert view["kind"] == "plugin_check"
      assert_receive {:checked, @bundled, [full?: true]}
      assert %{"result" => result} = await(view, jobs())
      assert result == %{"name" => @bundled, "status" => "ready", "live_probe" => true}
    end

    test "a plugin that is not ready is refused with the ladder's own sentence" do
      check = fn _name, _opts -> {:error, {:not_ready, :needs_auth}} end

      assert {:ok, view} = Plugins.check_start(@bundled, jobs: jobs(), check: check)

      finished = await(view, jobs())
      assert finished["failure"]["code"] == "refused"
      assert finished["failure"]["sentence"] =~ "waiting for a sign-in"
    end

    test "a check that failed for another reason publishes a fixed sentence" do
      check = fn _name, _opts -> {:error, {:probe_crashed, "/Users/example/.fermix/plugins"}} end

      log =
        capture_log(fn ->
          assert {:ok, view} = Plugins.check_start(@bundled, jobs: jobs(), check: check)

          assert await(view, jobs())["failure"]["sentence"] ==
                   "The check did not finish. See the daemon log."
        end)

      assert log =~ "probe_crashed"
    end
  end

  describe "the workspace flow" do
    test "a discovery records what it found so the row can republish it", %{
      home: home,
      discovery: server
    } do
      install_remote(home)
      discover = fn _plugin, _opts -> {:ok, [%{id: "ws_alpha", label: "Alpha"}]} end

      assert {:ok, view} =
               Plugins.workspaces_discover_start(@remote,
                 jobs: jobs(),
                 discovery: server,
                 discover: discover
               )

      assert view["kind"] == "plugin_workspaces_discover"
      assert view["budget_ms"] == 60_000
      assert %{"result" => %{"found" => 1}} = await(view, jobs())
      assert Discovery.fetch(@remote, discovery: server) == [%{id: "ws_alpha", label: "Alpha"}]
    end

    test "a selection binds through the reconnect that owns it", %{home: home} do
      install_remote(home)

      parent = self()

      select = fn _plugin, opts ->
        send(parent, {:selected, Keyword.take(opts, [:access_profile, :workspace_id])})
        :ok
      end

      selection = %{"profile" => "retrieval", "workspace_id" => "ws_alpha", "label" => "Alpha"}

      assert {:ok, view} =
               Plugins.workspace_select_start(@remote, selection, jobs: jobs(), select: select)

      assert view["kind"] == "plugin_workspace_select"
      assert %{"result" => %{"bound" => true}} = await(view, jobs())
      assert_received {:selected, [access_profile: "retrieval", workspace_id: "ws_alpha"]}
    end

    test "an access profile the manifest never declared is refused inside the job", %{home: home} do
      install_remote(home)

      select = fn _plugin, _opts -> {:error, {:invalid_access_profile, @remote, "captur"}} end
      selection = %{"profile" => "captur", "workspace_id" => "ws_alpha", "label" => "Alpha"}

      assert {:ok, view} =
               Plugins.workspace_select_start(@remote, selection, jobs: jobs(), select: select)

      finished = await(view, jobs())
      assert finished["failure"]["code"] == "refused"
      assert finished["failure"]["sentence"] == "This plugin does not offer that access level."
    end

    test "a plugin that binds no workspace is refused at the request" do
      assert {:error, {:invalid_params, "name", sentence}} =
               Plugins.workspaces_discover_start(@bundled, jobs: jobs())

      assert sentence == "This plugin does not bind to a workspace."
    end
  end

  # `auth.start` addresses a plugin by the one prefix the contract publishes, and
  # what it refuses is a property of the plugin's own credential kind.
  describe "a plugin sign-in" do
    test "a plugin whose credential is a typed token has no browser flow", %{home: home} do
      install_remote(home)

      assert {:error, {:invalid_params, "provider", sentence}} =
               ManagementAuth.start("plugin:" <> @remote, jobs: jobs())

      assert sentence == "This plugin signs in with a token, not a browser."
    end

    test "a plugin that needs no sign-in says so", %{home: home} do
      install_configurable(home)

      assert {:error, {:invalid_params, "provider", sentence}} =
               ManagementAuth.start("plugin:" <> @configurable, jobs: jobs())

      assert sentence == "This plugin needs no sign-in."
    end
  end

  describe "an outside edit" do
    # The plugin family persists through its own tail, so the refusal reaches the
    # wire as the tagged error the router renders rather than as a bare failure.
    test "refuses the write and names the section", %{home: home} do
      File.write!(
        Path.join(home, "config.toml"),
        "[fermix_core.providers.openai]\napi_key = \"a\"\n"
      )

      :ok = RestartState.record_persisted_baseline()

      File.write!(
        Path.join(home, "config.toml"),
        "[fermix_core.providers.openai]\napi_key = \"b\"\n"
      )

      assert {:error, {:external_change, sections}} = Plugins.enable(@bundled)
      assert "providers" in sections
    end
  end

  # --- helpers ---

  defp row(rows, name) do
    Enum.find(rows, &(&1["name"] == name)) || flunk("no row for #{name}")
  end

  # The baked catalog offers no hosted plugin, so the catalog half's hosted
  # sentence is proven on the baked entries plus one `remote_mcp` entry.
  defp catalog_with_hosted(home) do
    baked =
      :fermix_core
      |> Application.app_dir("priv/plugins/index.json")
      |> File.read!()
      |> Jason.decode!()

    base = "https://example.com/acme-1.0.0"

    hosted = %{
      "name" => "acme",
      "display_name" => "Acme",
      "category" => "productivity",
      "auth_type" => "api_key",
      "rails" => ["mcp"],
      "runtime_kind" => "remote_mcp",
      "latest" => "1.0.0",
      "yanked" => [],
      "versions" => [
        %{
          "version" => "1.0.0",
          "published_at" => "2026-06-07T00:00:00Z",
          "min_core_version" => "0.1.0",
          "plugin_api" => 3,
          "artifacts" => [
            %{
              "target" => "any",
              "url" => base <> ".tar.gz",
              "sha256" => String.duplicate("a", 64),
              "sig_url" => base <> ".tar.gz.sig",
              "cert_url" => base <> ".tar.gz.pem"
            }
          ]
        }
      ]
    }

    DistFixtures.write_index(Path.join(home, "hosted-index.json"), baked["plugins"] ++ [hosted])
  end

  # Read out of the baked catalog rather than named here: the entry that is in
  # the index and nowhere else changes with every catalog sync.
  defp catalog_only_name do
    {:ok, %{"plugins" => rows}} = Plugins.list()
    row = Enum.find(rows, &(&1["installed"] == false)) || flunk("the catalog has no remainder")
    row["name"]
  end

  defp jobs, do: [server: jobs_server()]

  defp jobs_server do
    case Process.whereis(:management_plugins_jobs) do
      nil -> start_jobs()
      pid -> pid
    end
  end

  defp start_jobs do
    tasks = :"management_plugins_tasks_#{System.unique_integer([:positive])}"
    start_supervised!({Task.Supervisor, name: tasks}, id: tasks)

    start_supervised!({Jobs, name: :management_plugins_jobs, task_supervisor: tasks})
  end

  defp start_discovery do
    start_supervised!({Discovery, name: :management_plugins_discovery})
    :management_plugins_discovery
  end

  defp await(view, jobs_opts),
    do: await(view["job_id"], jobs_opts, div(@arrival_ms, @poll_ms))

  defp await(job_id, jobs_opts, 0) do
    {:ok, view} = Jobs.get(job_id, jobs_opts)
    flunk("job #{job_id} never finished: #{inspect(view)}")
  end

  defp await(job_id, jobs_opts, attempts) do
    {:ok, view} = Jobs.get(job_id, jobs_opts)

    if view["status"] == "running" do
      Process.sleep(@poll_ms)
      await(job_id, jobs_opts, attempts - 1)
    else
      view
    end
  end

  defp enable_remote do
    Application.put_env(:fermix_core, :plugin_secrets, %{@remote => "token"})
    {:ok, _snapshot} = PluginConfig.enable(@remote)

    {:ok, _snapshot} =
      PluginConfig.set_workspace_selection(@remote,
        access_profile: "retrieval",
        workspace_id: "ws_alpha",
        workspace_label: "Alpha"
      )

    :ok
  end

  defp install_remote(home) do
    store = ConfigStore.workspace_paths().plugins
    fixtures = Path.join(home, "fixtures")
    File.mkdir_p!(fixtures)
    DistStore.ensure!(store)
    DistVerifierStub.init()
    on_exit(&DistVerifierStub.cleanup/0)

    :ok = DistFixtures.install_remote_plugin(store, fixtures, @remote, "1.0.0", remote_manifest())
    :ok = DistVerifierStub.allow(@remote, "1.0.0")
  end

  # A plain local plugin with one declared config key: the setting rows are a
  # manifest fact, and no bundled plugin declares one.
  defp install_configurable(_home) do
    store = ConfigStore.workspace_paths().plugins
    DistStore.ensure!(store)
    dir = DistStore.version_dir(store, @configurable, "1.0.0")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "plugin.json"), Jason.encode!(configurable_manifest()))
    :ok = DistStore.activate(store, @configurable, "1.0.0")

    :ok =
      DistStore.record(store, @configurable, %{
        "version" => "1.0.0",
        "sha256" => String.duplicate("0", 64),
        "h1" => String.duplicate("0", 64),
        "plugin_api" => 2,
        "min_core_version" => "0.1.0"
      })
  end

  defp install_regional(_home) do
    store = ConfigStore.workspace_paths().plugins
    DistStore.ensure!(store)
    dir = DistStore.version_dir(store, @regional, "1.0.0")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "plugin.json"), Jason.encode!(regional_manifest()))
    :ok = DistStore.activate(store, @regional, "1.0.0")

    :ok =
      DistStore.record(store, @regional, %{
        "version" => "1.0.0",
        "sha256" => String.duplicate("0", 64),
        "h1" => String.duplicate("0", 64),
        "plugin_api" => 2,
        "min_core_version" => "0.1.0"
      })
  end

  defp regional_manifest do
    %{
      "schema_version" => 2,
      "name" => @regional,
      "display_name" => "Region Demo",
      "description" => "A plugin whose provider serves one account region at a time.",
      "category" => "developer",
      "version" => "1.0.0",
      "min_core_version" => "0.1.0",
      "plugin_api" => 2,
      "auth" => %{
        "type" => "oauth2",
        "provider" => "tesla",
        "profile_key" => @regional,
        "account_mode" => "single",
        "scopes" => ["openid"]
      },
      "health_check" => %{"kind" => "local_readiness", "requires_auth" => true},
      "tools" => []
    }
  end

  defp store_regional_grant(extra) do
    :ok =
      AuthStore.write(
        "#{@regional}:primary",
        Enum.into(extra, %{
          auth_mode: "oauth2",
          provider: "tesla",
          granted_scopes: ["openid"],
          tokens: %{access_token: "AT", refresh_token: "RT"},
          expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
          last_refresh: nil,
          status: "wrong_region"
        })
      )
  end

  defp host_runtime_row(probe) do
    {:ok, %{"plugins" => rows}} = Plugins.list(probe: probe)
    row(rows, @host_runtime)
  end

  defp install_host_runtime_plugin do
    store = ConfigStore.workspace_paths().plugins
    DistStore.ensure!(store)
    dir = DistStore.version_dir(store, @host_runtime, "1.0.0")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "plugin.json"), Jason.encode!(host_runtime_manifest()))
    :ok = DistStore.activate(store, @host_runtime, "1.0.0")

    :ok =
      DistStore.record(store, @host_runtime, %{
        "version" => "1.0.0",
        "sha256" => String.duplicate("0", 64),
        "h1" => String.duplicate("0", 64),
        "plugin_api" => 2,
        "min_core_version" => "0.1.0"
      })
  end

  defp host_runtime_manifest do
    %{
      "schema_version" => 2,
      "name" => @host_runtime,
      "display_name" => "Node Demo",
      "description" => "A local plugin that runs on the host's node.",
      "category" => "developer",
      "version" => "1.0.0",
      "min_core_version" => "0.1.0",
      "plugin_api" => 2,
      "auth" => %{"type" => "none"},
      "runtime" => %{
        "kind" => "node",
        "min_version" => "20",
        "command" => "node",
        "args" => ["src/index.js"],
        "vendored" => false
      },
      "tools" => [
        %{
          "name" => "nodedemo_read",
          "description" => "Read the thing.",
          "read_only" => true,
          "rail" => "mcp",
          "parameters" => %{"type" => "object", "properties" => %{}}
        }
      ]
    }
  end

  defp helper_wanted(value, enabled \\ [@runtime_gated]) do
    Application.put_env(:fermix_core, :plugins,
      enabled: enabled,
      entries: %{@runtime_gated => [{"ALLOW_HELPER", value}]}
    )
  end

  defp ended(detail, tail),
    do: %{status: :remote_unreachable, detail: detail, stderr_tail: tail}

  # A stop by the supervisor, as a reload makes one: the owner of the program
  # shuts down with nothing of its own to say.
  defp stopped_by_fermix do
    source = {:plugin, @runtime_gated}
    owner = start_supervised!({Agent, fn -> nil end}, id: :helper_owner)
    {:ok, generation} = RuntimeStatus.register_owner(@helper_status, source, owner)
    :ok = stop_supervised!(:helper_owner)

    {:ok, %{generation: ^generation, detail: :shutdown}} =
      RuntimeStatus.fetch(@helper_status, source)

    :ok
  end

  # What a check of the helper is handed: the stand-in for the supervisor, and a
  # status table of the test's own.
  defp helper_check(extra \\ []) do
    extra ++
      [
        jobs: jobs(),
        probe: [target: @runtime_target],
        check: fn _name, _opts -> {:ok, %{status: :ready, live_probe?: false}} end,
        mcp_supervisor: HelperTree,
        runtime_status: @helper_status
      ]
  end

  defp script_helper(steps, opts \\ []) do
    alive? = Keyword.get(opts, :alive?, false)
    NamedAgent.start!(@helper_script, fn -> %{steps: steps, alive?: alive?} end)
  end

  defp helper_entry(:connecting) do
    source = {:plugin, @runtime_gated}
    {:ok, generation} = RuntimeStatus.register_owner(@helper_status, source, self())
    generation
  end

  defp helper_entry(:exited, tail) do
    generation = helper_entry(:connecting)
    source = {:plugin, @runtime_gated}
    :ok = RuntimeStatus.put_exited(@helper_status, source, generation, tail)
    generation
  end

  defp helper_put(generation, status),
    do: RuntimeStatus.put(@helper_status, {:plugin, @runtime_gated}, generation, status)

  defp helper_opts(entry) do
    entries = %{{:plugin, @runtime_gated} => entry}
    [probe: [target: @runtime_target], runtime_entries: fn -> entries end]
  end

  defp helper_row(entry) do
    {:ok, %{"plugins" => rows}} = Plugins.list(helper_opts(entry))
    row(rows, @runtime_gated)
  end

  defp install_runtime_gated(_home) do
    store = ConfigStore.workspace_paths().plugins
    DistStore.ensure!(store)
    dir = DistStore.version_dir(store, @runtime_gated, "1.0.0")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "plugin.json"), Jason.encode!(runtime_gated_manifest()))

    command = Path.join([dir, "bin", @runtime_target, "rtgatedemo-helper"])
    File.mkdir_p!(Path.dirname(command))
    File.write!(command, "#!/bin/sh\n")
    File.chmod!(command, 0o755)

    :ok = DistStore.activate(store, @runtime_gated, "1.0.0")

    :ok =
      DistStore.record(store, @runtime_gated, %{
        "version" => "1.0.0",
        "sha256" => String.duplicate("0", 64),
        "h1" => String.duplicate("0", 64),
        "plugin_api" => 2,
        "min_core_version" => "0.1.0"
      })
  end

  defp runtime_gated_manifest do
    %{
      "schema_version" => 2,
      "name" => @runtime_gated,
      "display_name" => "Runtime Gate Demo",
      "description" => "A local plugin whose helper process is gated on a setting.",
      "category" => "developer",
      "version" => "1.0.0",
      "min_core_version" => "0.1.0",
      "plugin_api" => 2,
      "auth" => %{"type" => "none"},
      "runtime" => %{
        "kind" => "binary",
        "command" => "rtgatedemo-helper",
        "vendored" => true,
        "requires_setting" => "ALLOW_HELPER"
      },
      "config" => [
        %{
          "key" => "ALLOW_HELPER",
          "prompt" => "Run the helper",
          "required" => false,
          "kind" => "boolean"
        }
      ],
      "tools" => [
        %{
          "name" => "rtgatedemo_do",
          "description" => "Do the thing.",
          "read_only" => false,
          "rail" => "mcp"
        }
      ],
      "skills" => []
    }
  end

  defp install_gated(_home) do
    store = ConfigStore.workspace_paths().plugins
    DistStore.ensure!(store)
    dir = DistStore.version_dir(store, @gated, "1.0.0")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "plugin.json"), Jason.encode!(gated_manifest()))
    :ok = DistStore.activate(store, @gated, "1.0.0")

    :ok =
      DistStore.record(store, @gated, %{
        "version" => "1.0.0",
        "sha256" => String.duplicate("0", 64),
        "h1" => String.duplicate("0", 64),
        "plugin_api" => 2,
        "min_core_version" => "0.1.0"
      })
  end

  defp gated_manifest do
    %{
      "schema_version" => 2,
      "name" => @gated,
      "display_name" => "Gate Demo",
      "description" => "A local plugin whose write tool is gated on a setting.",
      "category" => "developer",
      "version" => "1.0.0",
      "min_core_version" => "0.1.0",
      "plugin_api" => 2,
      "auth" => %{"type" => "none"},
      "config" => [%{"key" => "ALLOW_WAKE", "prompt" => "Allow waking", "required" => false}],
      "tools" => [
        %{
          "name" => "gatedemo_read",
          "description" => "Read state.",
          "read_only" => true,
          "rail" => "http",
          "parameters" => %{"type" => "object", "properties" => %{}},
          "request" => %{"method" => "GET", "url" => "https://provider.test/read"}
        },
        %{
          "name" => "gatedemo_wake",
          "description" => "Wake it.",
          "read_only" => false,
          "requires_setting" => "ALLOW_WAKE",
          "rail" => "http",
          "parameters" => %{"type" => "object", "properties" => %{}},
          "request" => %{"method" => "POST", "url" => "https://provider.test/wake"}
        }
      ],
      "skills" => []
    }
  end

  defp configurable_manifest do
    %{
      "schema_version" => 2,
      "name" => @configurable,
      "display_name" => "Setting Demo",
      "description" => "A local plugin with one declared setting.",
      "category" => "developer",
      "version" => "1.0.0",
      "min_core_version" => "0.1.0",
      "plugin_api" => 2,
      "auth" => %{"type" => "none"},
      "config" => [
        %{"key" => "DEMO_FOLDER", "prompt" => "Folder to read", "required" => true},
        %{
          "key" => "DEMO_WAKE",
          "prompt" => "Allow waking",
          "required" => false,
          "kind" => "boolean"
        }
      ],
      "tools" => [],
      "skills" => []
    }
  end

  defp remote_manifest do
    %{
      "schema_version" => 2,
      "plugin_api" => 3,
      "min_core_version" => "0.1.0",
      "name" => @remote,
      "display_name" => "Workspace Demo",
      "description" => "A remote MCP plugin with a single-workspace resource scope.",
      "category" => "productivity",
      "version" => "1.0.0",
      "default_enabled" => false,
      "auth" => %{
        "type" => "api_key",
        "key_name" => "WORKSPACEDEMO_TOKEN",
        "header" => "Authorization",
        "scheme" => "Bearer",
        "prompt" => "Paste a token"
      },
      "runtime" => %{
        "kind" => "remote_mcp",
        "transport" => "streamable_http",
        "protocol_version" => "2025-06-18",
        "base_url" => "https://mcp.example.com",
        "mcp_path" => "/mcp",
        "tool_name_mode" => "preserve"
      },
      "tool_profiles" => [
        %{
          "name" => "retrieval",
          "display_name" => "Retrieval only",
          "default" => true,
          "required_credential_scope" => "read",
          "scope_visibility" => "none",
          "tools" => ["workspacedemo_search"]
        },
        %{
          "name" => "capture",
          "display_name" => "Retrieval and capture",
          "default" => false,
          "required_credential_scope" => "write",
          "scope_visibility" => "none",
          "tools" => ["workspacedemo_search", "workspacedemo_write"]
        }
      ],
      "setup_tools" => ["workspacedemo_list_workspaces"],
      "resource_scope" => %{
        "kind" => "single_workspace",
        "discovery_tool" => "workspacedemo_list_workspaces",
        "id_field" => "id",
        "label_field" => "name",
        "argument" => "workspaceId"
      },
      "budgets" => %{"agent_turn_calls" => 20, "agent_turn_paginated_calls" => 5},
      "result_contract" => %{
        "kind" => "json_boolean",
        "success_field" => "ok",
        "status_field" => "status",
        "message_field" => "message"
      },
      "tools" => [workspaces_tool(), search_tool(), write_tool()],
      "skills" => []
    }
  end

  defp workspaces_tool do
    sign(%{
      "name" => "workspacedemo_list_workspaces",
      "description" => "List workspaces available to the connected token.",
      "policy_class" => "external_api",
      "read_only" => true,
      "replay_safe" => false,
      "required_credential_scope" => "read",
      "rail" => "mcp",
      "collection_policy" => nil,
      "argument_guards" => [],
      "parameters" => %{"type" => "object", "properties" => %{}},
      "output_schema" => nil,
      "upstream_annotations" => nil
    })
  end

  defp search_tool do
    sign(%{
      "name" => "workspacedemo_search",
      "description" => "Search a workspace.",
      "policy_class" => "external_api",
      "read_only" => true,
      "replay_safe" => true,
      "required_credential_scope" => "read",
      "rail" => "mcp",
      "collection_policy" => nil,
      "argument_guards" => [],
      "parameters" => %{
        "type" => "object",
        "properties" => %{
          "workspaceId" => %{"type" => "string"},
          "query" => %{"type" => "string"}
        },
        "required" => ["workspaceId", "query"]
      },
      "output_schema" => nil,
      "upstream_annotations" => nil
    })
  end

  defp write_tool do
    sign(%{
      "name" => "workspacedemo_write",
      "description" => "Append to a note.",
      "policy_class" => "external_api",
      "read_only" => false,
      "replay_safe" => false,
      "required_credential_scope" => "write",
      "rail" => "mcp",
      "collection_policy" => nil,
      "argument_guards" => [],
      "parameters" => %{
        "type" => "object",
        "properties" => %{
          "workspaceId" => %{"type" => "string"},
          "text" => %{"type" => "string"}
        }
      },
      "output_schema" => nil,
      "upstream_annotations" => nil
    })
  end

  defp sign(tool) do
    {:ok, digest} =
      CanonicalJson.descriptor_digest(
        Map.fetch!(tool, "name"),
        Map.fetch!(tool, "parameters"),
        Map.get(tool, "output_schema"),
        Map.get(tool, "upstream_annotations")
      )

    Map.put(tool, "descriptor_sha256", digest)
  end

  defp restore(app, key, nil), do: Application.delete_env(app, key)
  defp restore(app, key, value), do: Application.put_env(app, key, value)
end
