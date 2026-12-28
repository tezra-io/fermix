defmodule Fermix.CLI.PluginsCommandTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias Fermix.CLI.PluginsCommand
  alias FermixCore.Auth.ClientRejection
  alias FermixCore.Auth.Store
  alias FermixCore.Auth.TokenManager
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Plugins.Config
  alias FermixCore.Plugins.Dist.Store, as: DistStore
  alias FermixCore.Plugins.Runtime
  alias FermixTestSupport.DistFetcherStub
  alias FermixTestSupport.DistFixtures
  alias FermixTestSupport.DistVerifierStub
  alias FermixTestSupport.FakeDaemonSocket
  alias FermixTestSupport.TreeLessSecretWriter

  setup {FermixTestSupport.AppSettings, :restore_on_exit}

  setup do
    home = FermixTestSupport.SafeRm.make_tmp_dir!("plugins-command")
    old_home = System.get_env("FERMIX_HOME")
    plugins = Application.get_env(:fermix_core, :plugins, [])
    oauth = Application.get_env(:fermix_core, :oauth, %{})
    # `auth set` stores a key through the config, which puts it in
    # :plugin_secrets; left there, a later test's save of the whole config
    # writes it again.
    plugin_secrets = Application.get_env(:fermix_core, :plugin_secrets, %{})

    System.put_env("FERMIX_HOME", home)
    Application.put_env(:fermix_core, :plugins, [])
    Application.put_env(:fermix_core, :oauth, %{})
    Application.put_env(:fermix_core, :plugin_secrets, %{})
    _ = Runtime.reload()

    on_exit(fn ->
      case old_home do
        nil -> System.delete_env("FERMIX_HOME")
        value -> System.put_env("FERMIX_HOME", value)
      end

      Application.put_env(:fermix_core, :plugins, plugins)
      Application.put_env(:fermix_core, :oauth, oauth)
      Application.put_env(:fermix_core, :plugin_secrets, plugin_secrets)

      CapabilityRegistry.unregister_kind(CapabilityRegistry, :builtin,
        metadata: %{plugin_owned?: true}
      )

      _ = Runtime.reload()
      FermixTestSupport.SafeRm.rm_rf!(home)
    end)

    %{home: home}
  end

  test "catalog emits plugin metadata as json" do
    output =
      capture_io(fn ->
        assert PluginsCommand.run(["catalog", "--json"]) == 0
      end)

    assert %{"plugins" => plugins} = Jason.decode!(output)
    assert Enum.any?(plugins, &(&1["name"] == "google_calendar"))
    assert Enum.any?(plugins, &(&1["name"] == "gmail"))
    assert Enum.any?(plugins, &(&1["name"] == "google_drive"))
    refute Enum.any?(plugins, &(&1["name"] == "weather"))
  end

  test "enable and disable persist plugin config", %{home: home} do
    stderr =
      capture_io(:stderr, fn ->
        output =
          capture_io(fn ->
            assert PluginsCommand.run(["enable", "google_drive"]) == 0
          end)

        assert output =~ "enabled google_drive"

        assert "google_drive" in Keyword.get(
                 Application.get_env(:fermix_core, :plugins),
                 :enabled
               )

        output =
          capture_io(fn ->
            assert PluginsCommand.run(["disable", "google_drive"]) == 0
          end)

        assert output =~ "disabled google_drive"
        assert Keyword.get(Application.get_env(:fermix_core, :plugins), :enabled) == []
      end)

    # No daemon is listening in tests — the CLI must say so out loud.
    assert stderr =~ "daemon not running — changes apply on next start"

    contents = File.read!(Path.join(home, "config.toml"))
    assert contents =~ "[fermix_core.plugins.google_drive]"
    assert contents =~ "enabled = false"
  end

  test "reload refreshes plugin-owned capabilities" do
    :ok =
      CapabilityRegistry.unregister_kind(CapabilityRegistry, :builtin,
        metadata: %{plugin_owned?: true}
      )

    Application.put_env(:fermix_core, :plugins,
      enabled: ["google_calendar"],
      entries: %{
        "google_calendar" => [auth_profile: "google_calendar:primary"]
      }
    )

    Application.put_env(:fermix_core, :oauth, %{
      "google" => [client_id: "123.apps.googleusercontent.com", client_secret: "desktop-secret"]
    })

    :ok =
      Store.write("google_calendar:primary", %{
        auth_mode: "oauth2",
        provider: "google",
        account: %{email: "suj@example.com"},
        granted_scopes: [
          "openid",
          "email",
          "profile",
          "https://www.googleapis.com/auth/calendar.readonly"
        ],
        tokens: %{access_token: "AT", refresh_token: "RT"},
        expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
        last_refresh: DateTime.utc_now(),
        status: "ready"
      })

    assert :error = CapabilityRegistry.find("google_calendar_search_events")

    output =
      capture_io(fn ->
        assert PluginsCommand.run(["reload"]) == 0
      end)

    assert output =~ "plugins reloaded"
    assert {:ok, capability} = CapabilityRegistry.find("google_calendar_search_events")
    assert capability.metadata[:plugin] == "google_calendar"
  end

  test "auth status reports missing local account" do
    output =
      capture_io(fn ->
        assert PluginsCommand.run(["auth", "status", "google_calendar"]) == 0
      end)

    assert output =~ "google_calendar"
    assert output =~ "missing"
  end

  # The refusal used to print as the vendor's raw body with "Token" redacted to
  # "[REDACTED]". Every auth verb shares one error renderer, so the refresh verb
  # proves it hermetically: the manager serving the profile is the test's own,
  # registered where the supervisor looks, answering through a plug.
  test "a refused sign-in client prints the sentence that names the fix" do
    profile = "google_calendar:cli-refused"

    Application.put_env(:fermix_core, :plugins,
      enabled: ["google_calendar"],
      entries: %{"google_calendar" => [auth_profile: profile]}
    )

    Application.put_env(:fermix_core, :oauth, %{
      "google" => [client_id: "123.apps.googleusercontent.com", client_secret: "stale"]
    })

    :ok =
      Store.write(profile, %{
        auth_mode: "oauth2",
        provider: "google",
        granted_scopes: [],
        tokens: %{access_token: "AT", refresh_token: "RT"},
        expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
        last_refresh: nil,
        status: "ready"
      })

    refusing = fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(401, Jason.encode!(%{"error" => "invalid_client"}))
    end

    start_supervised!(
      {TokenManager,
       name: {:via, Registry, {FermixCore.Auth.TokenRegistry, profile}},
       auth_profile: profile,
       req_options: [plug: refusing]}
    )

    detail = %{
      provider: "google",
      provider_name: "Google",
      status: 401,
      error: "invalid_client",
      description: nil
    }

    stderr =
      capture_io(:stderr, fn ->
        capture_log(fn ->
          assert PluginsCommand.run(["auth", "refresh", "google_calendar"]) == 1
        end)
      end)

    assert stderr =~ "fermix plugins: " <> ClientRejection.sentence(detail)
    refute stderr =~ "[REDACTED]"
  end

  # TOKEN-6: the logout deletes the entry here, then tells a running daemon to
  # drop the tokens it still holds for the profile, and its plugin child's token
  # file, the way the other verbs ask it to re-apply their config.
  describe "auth logout" do
    setup do
      socket_home = FakeDaemonSocket.fermix_home!()
      profile = "google_calendar:cli-logout"

      Application.put_env(:fermix_core, :plugins,
        enabled: ["google_calendar"],
        entries: %{"google_calendar" => [auth_profile: profile]}
      )

      :ok =
        Store.write(profile, %{
          auth_mode: "oauth2",
          provider: "google",
          granted_scopes: [],
          tokens: %{access_token: "AT", refresh_token: "RT"},
          expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
          last_refresh: nil,
          status: "ready"
        })

      %{socket_home: socket_home, profile: profile}
    end

    test "with no daemon running, it logs out here and says only that", %{profile: profile} do
      stderr =
        capture_io(:stderr, fn ->
          output =
            capture_io(fn ->
              assert PluginsCommand.run(["auth", "logout", "google_calendar"]) == 0
            end)

          assert output == "logged out google_calendar\n"
        end)

      assert stderr == ""
      assert {:error, {:provider_missing, _}} = Store.read(profile)
    end

    test "tells a running daemon to forget the plugin's profile", ctx do
      daemon = FakeDaemonSocket.serve_once(ctx.socket_home, %{"status" => "ok"})

      stderr =
        capture_io(:stderr, fn ->
          capture_io(fn ->
            assert PluginsCommand.run(["auth", "logout", "google_calendar"]) == 0
          end)
        end)

      profile = ctx.profile

      assert_receive {:fake_daemon_request,
                      %{"method" => "auth_forget", "params" => %{"profile" => ^profile}}}

      Task.await(daemon)
      assert stderr =~ "daemon dropped any tokens it held for #{profile}"
      assert {:error, {:provider_missing, _}} = Store.read(profile)
    end

    test "a daemon that cannot forget fails the logout loudly, and says the entry is gone",
         ctx do
      daemon =
        FakeDaemonSocket.serve_once(ctx.socket_home, %{"status" => "error", "reason" => "wedged"})

      stderr =
        capture_io(:stderr, fn ->
          capture_io(fn ->
            assert PluginsCommand.run(["auth", "logout", "google_calendar"]) == 1
          end)
        end)

      assert_receive {:fake_daemon_request, %{"method" => "auth_forget"}}
      Task.await(daemon)

      assert stderr =~
               "fermix plugins: logged out google_calendar here (its #{ctx.profile} entry is removed)"

      assert stderr =~ "the running daemon could not drop its tokens: wedged"

      # Production runs the daemon from the macOS app, so the CLI restart is
      # offered only for a daemon the operator runs.
      assert stderr =~
               "restart the daemon (from the Fermix app, or `fermix restart` for a daemon " <>
                 "you run yourself)"

      assert {:error, {:provider_missing, _}} = Store.read(ctx.profile)
    end

    # A logout whose notice failed leaves the grant gone and the daemon holding
    # the account; running it again must reach the daemon, as `fermix auth
    # logout` does, instead of failing on the missing grant.
    test "a grant that is already gone is a logout, and still tells the daemon", ctx do
      :ok = Store.delete_provider(ctx.profile)
      daemon = FakeDaemonSocket.serve_once(ctx.socket_home, %{"status" => "ok"})
      parent = self()

      stderr =
        capture_io(:stderr, fn ->
          output =
            capture_io(fn ->
              send(parent, {:status, PluginsCommand.run(["auth", "logout", "google_calendar"])})
            end)

          send(parent, {:stdout, output})
        end)

      profile = ctx.profile

      assert_receive {:fake_daemon_request,
                      %{"method" => "auth_forget", "params" => %{"profile" => ^profile}}}

      Task.await(daemon)
      assert_received {:status, 0}
      assert_received {:stdout, "google_calendar was already logged out\n"}
      assert stderr =~ "daemon dropped any tokens it held for #{profile}"
    end

    # The logout takes the profile lock with the refreshers' bounded wait, so a
    # profile another Fermix process keeps busy fails in seconds with a
    # sentence, and the grant stays. The test shortens that wait.
    test "a busy profile fails the logout with the try-again sentence", ctx do
      FermixTestSupport.ProfileLockWait.shorten!(ctx)
      File.write!(Store.profile_lock_path(ctx.profile, Store.path()), "0 a-refresh\n")
      parent = self()

      stderr =
        capture_io(:stderr, fn ->
          capture_io(fn ->
            send(parent, {:status, PluginsCommand.run(["auth", "logout", "google_calendar"])})
          end)
        end)

      assert_received {:status, 1}

      assert stderr ==
               "fermix plugins: Another Fermix process is refreshing or signing in to this " <>
                 "account. Try again shortly.\n"

      assert {:ok, _entry} = Store.read(ctx.profile)
    end
  end

  # M27 §7.1: the secret reaches `auth set` through a masked terminal read or
  # `--stdin`, never through argv where `ps` and the shell history see it.
  describe "auth set / auth clear" do
    setup %{home: home} do
      checkout = write_api_key_plugin(home, "discord", "Paste a Discord bot token")
      FermixTestSupport.SecretWriterStub.reset()
      Application.put_env(:fermix_core, :plugins, dev_local: checkout)

      on_exit(fn ->
        Application.delete_env(:fermix_core, :secret_terminal)
        FermixTestSupport.SecretWriterStub.reset()
      end)

      %{checkout: checkout}
    end

    test "prompts with the manifest label, never echoes the value, and keychains it" do
      use_terminal(FermixTestSupport.TtyTerminal)
      parent = self()

      prompt =
        capture_io(:stderr, fn ->
          output =
            capture_io("bot-token-xyz\n", fn ->
              assert PluginsCommand.run(["auth", "set", "discord"]) == 0
            end)

          send(parent, {:stdout, output})
        end)

      # The prompt is a notice on stderr; stdout carries only the result, so
      # `--json` stays parseable.
      assert prompt =~ "Paste a Discord bot token: "
      refute prompt =~ "bot-token-xyz"

      assert_received {:stdout, output}
      assert output =~ "stored api key for discord"
      refute output =~ "bot-token-xyz"

      assert_received {:secret_input_echo, false}
      assert_received {:secret_input_echo, true}

      assert {:ok, "bot-token-xyz"} =
               FermixTestSupport.SecretWriterStub.get(:discord_plugin_secret)
    end

    test "--stdin reads the secret from the pipe without prompting" do
      use_terminal(FermixTestSupport.PipedTerminal)
      parent = self()

      prompt =
        capture_io(:stderr, fn ->
          output =
            capture_io("bot-token-xyz\n", fn ->
              assert PluginsCommand.run(["auth", "set", "discord", "--stdin"]) == 0
            end)

          send(parent, {:stdout, output})
        end)

      refute prompt =~ "Paste a Discord bot token"
      assert_received {:stdout, output}
      assert output =~ "stored api key for discord"

      assert {:ok, "bot-token-xyz"} =
               FermixTestSupport.SecretWriterStub.get(:discord_plugin_secret)
    end

    test "the removed positional form exits non-zero with migration guidance" do
      use_terminal(FermixTestSupport.TtyTerminal)

      stderr =
        capture_io(:stderr, fn ->
          assert PluginsCommand.run(["auth", "set", "discord", "bot-token-xyz"]) == 2
        end)

      assert stderr =~ "fermix plugins auth set NAME"
      assert stderr =~ "--stdin"
      assert stderr =~ "rotate"

      # The refused value is never stored — the operator must rotate it.
      assert {:error, :missing_secret} =
               FermixTestSupport.SecretWriterStub.get(:discord_plugin_secret)
    end

    test "--stdin on a terminal refuses instead of waiting for an EOF that never comes" do
      use_terminal(FermixTestSupport.TtyTerminal)

      stderr =
        capture_io(:stderr, fn ->
          assert PluginsCommand.run(["auth", "set", "discord", "--stdin"]) == 1
        end)

      assert stderr =~ "stdin is a terminal"

      assert {:error, :missing_secret} =
               FermixTestSupport.SecretWriterStub.get(:discord_plugin_secret)
    end

    test "interactive entry off a terminal refuses instead of reading unmasked" do
      use_terminal(FermixTestSupport.PipedTerminal)

      stderr =
        capture_io(:stderr, fn ->
          assert PluginsCommand.run(["auth", "set", "discord"]) == 1
        end)

      assert stderr =~ "needs a terminal"
      assert stderr =~ "--stdin"

      assert {:error, :missing_secret} =
               FermixTestSupport.SecretWriterStub.get(:discord_plugin_secret)
    end

    test "auth clear deletes the keychain item, not just the config reference", ctx do
      use_terminal(FermixTestSupport.PipedTerminal)

      capture_io("bot-token-xyz\n", fn ->
        assert PluginsCommand.run(["auth", "set", "discord", "--stdin"]) == 0
      end)

      # The commit rewrote :plugins from the snapshot, so re-point the registry
      # at the dev_local checkout before the second verb.
      Application.put_env(:fermix_core, :plugins, dev_local: ctx.checkout)

      output =
        capture_io(fn ->
          assert PluginsCommand.run(["auth", "clear", "discord"]) == 0
        end)

      assert output =~ "deleted the stored api key for discord"
      assert output =~ "revoke it with the provider"

      assert {:error, :missing_secret} =
               FermixTestSupport.SecretWriterStub.get(:discord_plugin_secret)
    end
  end

  # Every verb here runs in the world an installed binary gives it: no command
  # host, so each keychain call must run inline or the verb dies with the
  # command host error instead of doing its work.
  describe "in the tree-less CLI world" do
    setup %{home: home} do
      checkout =
        write_api_key_plugin(home, "discord", "Paste a Discord bot token", %{
          "config" => [%{"key" => "DISCORD_GUILD_ID", "prompt" => "Server id"}]
        })

      FermixTestSupport.SecretWriterStub.reset()

      on_exit(fn ->
        Application.delete_env(:fermix_core, :secret_terminal)
        FermixTestSupport.SecretWriterStub.reset()
      end)

      # The home holds a Discord key stored the way the daemon stores one:
      # keychained, `@keyring` on disk, and read back into the environment when
      # the verb's VM started.
      Application.put_env(:fermix_core, :plugins, dev_local: checkout)
      {:ok, _snapshot} = Config.set_plugin_secret("discord", "bot-token-xyz")

      enter_tree_less_world()
      use_terminal(FermixTestSupport.PipedTerminal)
      :ok
    end

    test "auth clear deletes the stored key and drops its reference", %{home: home} do
      output =
        capture_io(fn ->
          assert PluginsCommand.run(["auth", "clear", "discord"]) == 0
        end)

      assert output =~ "deleted the stored api key for discord"
      assert_received {:tree_less_keychain, :delete, :discord_plugin_secret}

      assert {:error, :missing_secret} =
               FermixTestSupport.SecretWriterStub.get(:discord_plugin_secret)

      refute File.read!(Path.join(home, "config.toml")) =~ ~r/^discord = /m
    end

    # One verb per saving call site, so a verb added later that saves without
    # the tree-less option fails here rather than on an operator's machine.
    test "every other verb that saves settings finishes, keychain calls inline" do
      capture_io(:stderr, fn ->
        run_verb(["config", "set", "discord", "DISCORD_GUILD_ID", "1234"])
        assert_received {:tree_less_keychain, :get, :discord_plugin_secret}

        run_verb(["enable", "discord"])
        assert_received {:tree_less_keychain, :get, :discord_plugin_secret}

        run_verb(["disable", "discord"])
        assert_received {:tree_less_keychain, :get, :discord_plugin_secret}

        capture_io("bot-token-rotated\n", fn ->
          assert PluginsCommand.run(["auth", "set", "discord", "--stdin"]) == 0
        end)

        assert_received {:tree_less_keychain, :put, :discord_plugin_secret}
      end)

      assert Config.plugin_settings("discord") == %{"DISCORD_GUILD_ID" => "1234"}
      assert Config.enabled_plugins() == []

      assert {:ok, "bot-token-rotated"} =
               FermixTestSupport.SecretWriterStub.get(:discord_plugin_secret)
    end

    # The key could not be read when the verb's VM started (a locked keychain,
    # an item deleted by hand), so the environment still holds `@keyring` and
    # the save's apply asks the keychain again.
    test "a key the keychain could not answer at start does not stop a save", %{home: home} do
      Application.put_env(:fermix_core, :plugin_secrets, %{"discord" => "@keyring"})
      FermixTestSupport.SecretWriterStub.reset()

      capture_io(:stderr, fn -> run_verb(["enable", "discord"]) end)

      assert_received {:tree_less_keychain, :get, :discord_plugin_secret}
      assert "discord" in Config.enabled_plugins()
      assert File.read!(Path.join(home, "config.toml")) =~ ~r/^discord = "@keyring"/m
    end
  end

  describe "dist verbs" do
    setup %{home: home} do
      fixtures = Path.join(home, "fixtures")
      File.mkdir_p!(fixtures)
      DistFetcherStub.init()
      DistVerifierStub.init()
      previous = Application.get_env(:fermix_core, :plugins_dist_opts)

      seed = Path.join(fixtures, "index.json")

      Application.put_env(:fermix_core, :plugins_dist_opts,
        fetcher: DistFetcherStub,
        verifier: DistVerifierStub,
        core_version: "0.5.0",
        target: "any",
        index_opts: [seed_path: seed],
        lock_opts: [attempts: 20, delay_ms: 2]
      )

      on_exit(fn ->
        DistFetcherStub.cleanup()
        DistVerifierStub.cleanup()
        restore_dist_opts(previous)
      end)

      %{fixtures: fixtures, seed: seed, plugins_root: Path.join(home, "plugins")}
    end

    test "install resolves, installs, and activates from the index", ctx do
      wire_index(ctx, "github", "1.2.0")
      DistVerifierStub.allow("github", "1.2.0")

      output =
        capture_io(fn ->
          assert PluginsCommand.run(["install", "github"]) == 0
        end)

      assert output =~ "installed github"
      assert DistStore.active_version(ctx.plugins_root, "github") == "1.2.0"
    end

    test "install NAME@VERSION fails loud on an unknown version", ctx do
      wire_index(ctx, "github", "1.2.0")

      stderr =
        capture_io(:stderr, fn ->
          assert PluginsCommand.run(["install", "github@9.9.9"]) == 1
        end)

      assert stderr =~ "version_not_found"
      refute DistStore.active_version(ctx.plugins_root, "github")
    end

    test "installed lists store entries as json", ctx do
      wire_index(ctx, "github", "1.2.0")
      DistVerifierStub.allow("github", "1.2.0")
      capture_io(fn -> assert PluginsCommand.run(["install", "github"]) == 0 end)

      output =
        capture_io(fn ->
          assert PluginsCommand.run(["installed", "--json"]) == 0
        end)

      assert %{"installed" => [row]} = Jason.decode!(output)
      assert row["name"] == "github"
      assert row["version"] == "1.2.0"
      assert row["status"] == "ready"
    end

    test "enable auto-installs an uninstalled catalog plugin, loud about the daemon", ctx do
      wire_index(ctx, "github", "1.2.0")
      DistVerifierStub.allow("github", "1.2.0")

      stderr =
        capture_io(:stderr, fn ->
          output =
            capture_io(fn ->
              assert PluginsCommand.run(["enable", "github"]) == 0
            end)

          assert output =~ "enabled github"
        end)

      assert stderr =~ "daemon not running — changes apply on next start"
      assert DistStore.active_version(ctx.plugins_root, "github") == "1.2.0"
      assert "github" in Keyword.get(Application.get_env(:fermix_core, :plugins), :enabled)
    end

    test "enable --json keeps stdout JSON-only during auto-install", ctx do
      wire_index(ctx, "github", "1.2.0")
      DistVerifierStub.allow("github", "1.2.0")

      stderr =
        capture_io(:stderr, fn ->
          output =
            capture_io(fn ->
              assert PluginsCommand.run(["enable", "github", "--json"]) == 0
            end)

          assert Jason.decode!(output) == %{"enabled" => "github"}
        end)

      assert stderr =~ "daemon not running — changes apply on next start"
      # The auto-install notice belongs on stderr (not the JSON stdout asserted
      # above) — that relocation is the whole point of this path.
      assert stderr =~ "github is not installed — installing from the catalog"
      assert DistStore.active_version(ctx.plugins_root, "github") == "1.2.0"
    end

    test "uninstall disables an enabled plugin and clears the store", ctx do
      wire_index(ctx, "github", "1.2.0")
      DistVerifierStub.allow("github", "1.2.0")

      capture_io(:stderr, fn ->
        capture_io(fn -> assert PluginsCommand.run(["enable", "github"]) == 0 end)

        output =
          capture_io(fn ->
            assert PluginsCommand.run(["uninstall", "github"]) == 0
          end)

        assert output =~ "uninstalled github"
      end)

      refute DistStore.active_version(ctx.plugins_root, "github")
      assert DistStore.installed(ctx.plugins_root) == %{}
      refute "github" in Keyword.get(Application.get_env(:fermix_core, :plugins), :enabled, [])
    end

    # `uninstall` disables an enabled plugin through its own call site, so it is
    # proven in the tree-less world on its own. The home keeps one keychained
    # secret, the plugin's sign-in client, so each save asks the keychain.
    test "enable and uninstall in the tree-less CLI world keep keychain calls inline", ctx do
      wire_index(ctx, "github", "1.2.0")
      DistVerifierStub.allow("github", "1.2.0")
      on_exit(fn -> FermixTestSupport.SecretWriterStub.reset() end)

      {:ok, _snapshot} =
        Config.set_oauth_provider("github", client_id: "Iv1.cli", client_secret: "gh-secret")

      enter_tree_less_world()

      capture_io(:stderr, fn ->
        run_verb(["enable", "github"])
        assert_received {:tree_less_keychain, :get, :github_oauth_client_secret}

        run_verb(["uninstall", "github"])
        assert_received {:tree_less_keychain, :get, :github_oauth_client_secret}
      end)

      assert DistStore.installed(ctx.plugins_root) == %{}
      refute "github" in Config.enabled_plugins()
    end

    test "uninstall refuses a bundled plugin and points at disable", ctx do
      _ = ctx

      stderr =
        capture_io(:stderr, fn ->
          assert PluginsCommand.run(["uninstall", "gmail"]) == 1
        end)

      assert stderr =~ "bundled"
      assert stderr =~ "disable"
    end

    test "upgrade moves to the index's latest and is idempotent", ctx do
      p1 = wire_index(ctx, "github", "1.2.0")
      DistVerifierStub.allow("github", "1.2.0")
      capture_io(fn -> assert PluginsCommand.run(["install", "github"]) == 0 end)

      {tgz2, sha2} = DistFixtures.build_tarball(ctx.fixtures, "github", "1.3.0")
      p2 = DistFixtures.wire(ctx.fixtures, "github", "1.3.0", tgz2, sha2, latest: "1.3.0")
      merged = %{p2 | "versions" => p2["versions"] ++ p1["versions"]}
      DistFixtures.write_index(ctx.seed, [merged])
      DistVerifierStub.allow("github", "1.3.0")

      output =
        capture_io(fn ->
          assert PluginsCommand.run(["upgrade", "github"]) == 0
        end)

      assert output =~ "upgraded github"
      assert DistStore.active_version(ctx.plugins_root, "github") == "1.3.0"

      output =
        capture_io(fn ->
          assert PluginsCommand.run(["upgrade", "github"]) == 0
        end)

      assert output =~ "github already up to date"
    end

    test "pin requires NAME@VERSION and activates the exact version", ctx do
      wire_index(ctx, "github", "1.2.0")
      DistVerifierStub.allow("github", "1.2.0")

      stderr =
        capture_io(:stderr, fn ->
          assert PluginsCommand.run(["pin", "github"]) == 1
        end)

      assert stderr =~ "NAME@VERSION"

      output =
        capture_io(fn ->
          assert PluginsCommand.run(["pin", "github@1.2.0"]) == 0
        end)

      assert output =~ "pinned github at 1.2.0"
      assert DistStore.active_version(ctx.plugins_root, "github") == "1.2.0"
    end

    test "gc exits clean", ctx do
      _ = ctx

      output =
        capture_io(fn ->
          assert PluginsCommand.run(["gc"]) == 0
        end)

      assert output =~ "gc complete"
    end

    test "config set persists a declared key and config prints it", ctx do
      install_config_plugin(ctx)

      stderr =
        capture_io(:stderr, fn ->
          output =
            capture_io(fn ->
              assert PluginsCommand.run([
                       "config",
                       "set",
                       "vaultdemo",
                       "DEMO_VAULT_PATH",
                       "/tmp/demo-vault"
                     ]) == 0
            end)

          assert output =~ "set vaultdemo DEMO_VAULT_PATH"
        end)

      assert stderr =~ "daemon not running — changes apply on next start"

      output =
        capture_io(fn ->
          assert PluginsCommand.run(["config", "vaultdemo", "--json"]) == 0
        end)

      assert %{"plugin" => "vaultdemo", "config" => [row]} = Jason.decode!(output)

      assert row == %{
               "key" => "DEMO_VAULT_PATH",
               "prompt" => "Path to your vault",
               "required" => true,
               "value" => "/tmp/demo-vault"
             }

      plain =
        capture_io(fn ->
          assert PluginsCommand.run(["config", "vaultdemo"]) == 0
        end)

      assert plain =~ "DEMO_VAULT_PATH"
      assert plain =~ "/tmp/demo-vault"
      assert plain =~ "required"
    end

    test "config set refuses an undeclared key and an unknown plugin", ctx do
      install_config_plugin(ctx)

      stderr =
        capture_io(:stderr, fn ->
          assert PluginsCommand.run(["config", "set", "vaultdemo", "NOT_DECLARED", "x"]) == 1
        end)

      assert stderr =~ "NOT_DECLARED"
      assert stderr =~ "does not declare"

      stderr =
        capture_io(:stderr, fn ->
          assert PluginsCommand.run(["config", "set", "ghost", "SOME_KEY", "x"]) == 1
        end)

      assert stderr =~ "ghost"
    end
  end

  defp use_terminal(module) do
    Application.put_env(:fermix_core, :secret_terminal, module)
  end

  # The keychain as an installed `fermix plugins` verb meets it. `cli_dispatch/2`
  # runs every such verb without the supervision tree, so no command host exists
  # to own a keychain helper, while `mix test` always boots one; the writer puts
  # the test back in the verb's world (see `TreeLessSecretWriter`).
  defp enter_tree_less_world do
    previous = Application.get_env(:fermix_core, :secret_writer)
    Application.put_env(:fermix_core, :secret_writer, TreeLessSecretWriter)
    :ok = TreeLessSecretWriter.watch()
    on_exit(fn -> restore_secret_writer(previous) end)
  end

  defp restore_secret_writer(nil), do: Application.delete_env(:fermix_core, :secret_writer)
  defp restore_secret_writer(value), do: Application.put_env(:fermix_core, :secret_writer, value)

  defp run_verb(argv) do
    capture_io(fn -> assert PluginsCommand.run(argv) == 0 end)
  end

  # An api_key plugin carrying the manifest `auth.prompt` the masked prompt
  # must use, seeded through the dev_local registry seam (no install pipeline).
  # `discord` because SecretPaths registers a plugin secret under that name.
  # `extra` merges further manifest fields, such as a `config` block.
  defp write_api_key_plugin(home, name, prompt, extra \\ %{}) do
    checkout = Path.join(home, "dev-plugins")
    dir = Path.join(checkout, name)
    File.mkdir_p!(dir)

    manifest = %{
      "schema_version" => 2,
      "name" => name,
      "display_name" => name,
      "description" => "#{name} api_key fixture",
      "category" => "communication",
      "version" => "1.0.0",
      "min_core_version" => "0.1.0",
      "plugin_api" => 2,
      "auth" => %{
        "type" => "api_key",
        "header" => "authorization",
        "scheme" => "Bot",
        "prompt" => prompt,
        "scopes" => []
      },
      "tools" => [],
      "skills" => []
    }

    File.write!(Path.join(dir, "plugin.json"), Jason.encode!(Map.merge(manifest, extra)))
    checkout
  end

  # An mcp-ish plugin whose manifest declares a `config` block, installed
  # through the dist seam so `Registry.find` resolves it.
  defp install_config_plugin(ctx) do
    wire_index(ctx, "vaultdemo", "1.0.0",
      manifest_extra: %{
        "config" => [
          %{"key" => "DEMO_VAULT_PATH", "prompt" => "Path to your vault", "required" => true}
        ]
      }
    )

    DistVerifierStub.allow("vaultdemo", "1.0.0")
    capture_io(fn -> assert PluginsCommand.run(["install", "vaultdemo"]) == 0 end)
  end

  # Build + wire a one-plugin catalog into the seed file the CLI reads
  # through the :index_opts seam (seed-only — there is no cache).
  defp wire_index(ctx, name, version, opts \\ []) do
    {tgz, sha} = DistFixtures.build_tarball(ctx.fixtures, name, version, opts)
    plugin = DistFixtures.wire(ctx.fixtures, name, version, tgz, sha, opts)
    DistFixtures.write_index(ctx.seed, [plugin])
    plugin
  end

  defp restore_dist_opts(nil), do: Application.delete_env(:fermix_core, :plugins_dist_opts)

  defp restore_dist_opts(value),
    do: Application.put_env(:fermix_core, :plugins_dist_opts, value)
end
