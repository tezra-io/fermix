defmodule FermixCore.Plugins.ConfigTest do
  use ExUnit.Case, async: false

  alias FermixCore.Auth.OAuthProviders
  alias FermixCore.Auth.Store
  alias FermixCore.Auth.TokenManager
  alias FermixCore.Auth.TokenRegistry
  alias FermixCore.Auth.TokenSupervisor
  alias FermixCore.Plugins.Config
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Setup.RestartState
  alias FermixCore.Setup.SecretWriter

  # Deletes fail, everything else behaves like the shared stub. It reports the
  # persisted config it saw at delete time so the test can pin that the
  # reference was still present when the keychain was asked to drop the item.
  defmodule FailingDeleteWriter do
    @moduledoc false

    @behaviour FermixCore.Setup.SecretWriter

    alias FermixTestSupport.SecretWriterStub

    @impl true
    def available?(opts \\ []), do: SecretWriterStub.available?(opts)

    @impl true
    def probe(opts \\ []), do: SecretWriterStub.probe(opts)

    @impl true
    def put(key, value, opts \\ []), do: SecretWriterStub.put(key, value, opts)

    @impl true
    def get(key, opts \\ []), do: SecretWriterStub.get(key, opts)

    @impl true
    def command_source(key, opts \\ []), do: SecretWriterStub.command_source(key, opts)

    @impl true
    def delete(_key, _opts \\ []) do
      send(self(), {:delete_attempted, File.read(ConfigStore.path())})
      {:error, {:helper_failed, "/usr/bin/security", 51, "keychain is locked"}}
    end
  end

  # Answers like the shared stub and reports the options each write and delete
  # carried, so a test can pin which world the caller claimed.
  defmodule OptsRecordingWriter do
    @moduledoc false

    @behaviour FermixCore.Setup.SecretWriter

    alias FermixTestSupport.SecretWriterStub

    @impl true
    def available?(opts \\ []), do: SecretWriterStub.available?(opts)

    @impl true
    def probe(opts \\ []), do: SecretWriterStub.probe(opts)

    @impl true
    def put(key, value, opts \\ []) do
      send(self(), {:keychain_opts, :put, key, opts})
      SecretWriterStub.put(key, value, opts)
    end

    @impl true
    def get(key, opts \\ []), do: SecretWriterStub.get(key, opts)

    @impl true
    def delete(key, opts \\ []) do
      send(self(), {:keychain_opts, :delete, key, opts})
      SecretWriterStub.delete(key, opts)
    end

    @impl true
    def command_source(key, opts \\ []), do: SecretWriterStub.command_source(key, opts)
  end

  setup {FermixTestSupport.AppSettings, :restore_on_exit}

  setup do
    home = FermixTestSupport.SafeRm.make_tmp_dir!("plugin-config")
    old_home = System.get_env("FERMIX_HOME")
    providers = Application.get_env(:fermix_core, :providers, [])
    tools = Application.get_env(:fermix_core, :tools, [])
    telegram = Application.get_env(:fermix_channels, :telegram, [])
    plugins = Application.get_env(:fermix_core, :plugins, [])
    oauth = Application.get_env(:fermix_core, :oauth, %{})
    # This module keychains plugin credentials, so it establishes and restores
    # :plugin_secrets too — a setup that establishes the world establishes all of it.
    plugin_secrets = Application.get_env(:fermix_core, :plugin_secrets, %{})
    secret_writer = Application.get_env(:fermix_core, :secret_writer)

    System.put_env("FERMIX_HOME", home)
    Application.put_env(:fermix_core, :providers, [])
    Application.put_env(:fermix_core, :tools, [])
    Application.put_env(:fermix_channels, :telegram, [])
    Application.put_env(:fermix_core, :plugins, [])
    Application.put_env(:fermix_core, :oauth, %{})
    Application.put_env(:fermix_core, :plugin_secrets, %{})
    FermixTestSupport.SecretWriterStub.reset()
    Application.put_env(:fermix_core, :secret_writer, FermixTestSupport.SecretWriterStub)
    TokenSupervisor.stop_profile("google_calendar:primary")

    # Two separate callbacks, restoration registered FIRST so it runs LAST:
    # ExUnit wraps each registered on_exit on its own, so a `stop_profile` that
    # exits can no longer strand this module's tmp FERMIX_HOME, its six app-env
    # keys and its stub writer on every later module in the VM.
    on_exit(fn ->
      case old_home do
        nil -> System.delete_env("FERMIX_HOME")
        value -> System.put_env("FERMIX_HOME", value)
      end

      Application.put_env(:fermix_core, :providers, providers)
      Application.put_env(:fermix_core, :tools, tools)
      Application.put_env(:fermix_channels, :telegram, telegram)
      Application.put_env(:fermix_core, :plugins, plugins)
      Application.put_env(:fermix_core, :oauth, oauth)
      Application.put_env(:fermix_core, :plugin_secrets, plugin_secrets)
      restore_secret_writer(secret_writer)
      FermixTestSupport.SecretWriterStub.reset()
      FermixTestSupport.SafeRm.rm_rf!(home)
    end)

    on_exit(fn -> TokenSupervisor.stop_profile("google_calendar:primary") end)

    %{home: home}
  end

  test "enables and disables a plugin while retaining auth profile config", %{home: home} do
    assert {:ok, _snapshot} = Config.enable("google_calendar")

    plugins = Application.get_env(:fermix_core, :plugins)
    assert Keyword.get(plugins, :enabled) == ["google_calendar"]
    entries = Keyword.fetch!(plugins, :entries)
    assert Keyword.get(entries["google_calendar"], :auth_profile) == "google_calendar:primary"

    assert {:ok, _snapshot} = Config.disable("google_calendar")

    plugins = Application.get_env(:fermix_core, :plugins)
    assert Keyword.get(plugins, :enabled) == []
    entries = Keyword.fetch!(plugins, :entries)
    assert Keyword.get(entries["google_calendar"], :enabled) == false
    assert Keyword.get(entries["google_calendar"], :auth_profile) == "google_calendar:primary"

    contents = File.read!(Path.join(home, "config.toml"))
    assert contents =~ "[fermix_core.plugins.google_calendar]"
    assert contents =~ "enabled = false"
  end

  test "disabling a plugin stops its retained credential refresh manager" do
    if is_nil(Process.whereis(TokenSupervisor)) do
      start_supervised!(TokenSupervisor)
    end

    Application.put_env(:fermix_core, :oauth, %{
      "google" => [client_id: "123.apps.googleusercontent.com", client_secret: "desktop-secret"]
    })

    :ok =
      Store.write("google_calendar:primary", %{
        auth_mode: "oauth2",
        provider: "google",
        account: %{email: "suj@example.com"},
        granted_scopes: ["https://www.googleapis.com/auth/calendar.readonly"],
        tokens: %{access_token: "AT", refresh_token: "RT"},
        expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
        last_refresh: DateTime.utc_now(),
        status: "ready"
      })

    assert {:ok, "AT"} = TokenManager.get_token("google_calendar:primary")
    assert Registry.lookup(TokenRegistry, "google_calendar:primary") != []

    assert {:ok, _snapshot} = Config.enable("google_calendar")
    assert {:ok, _snapshot} = Config.disable("google_calendar")

    assert Registry.lookup(TokenRegistry, "google_calendar:primary") == []
  end

  test "stores google oauth client config without auth tokens", %{home: home} do
    assert {:ok, _snapshot} =
             Config.set_oauth_provider("google",
               client_id: "123.apps.googleusercontent.com",
               client_secret: "desktop-secret",
               redirect_port: 1455
             )

    oauth = Application.get_env(:fermix_core, :oauth)
    google = Map.fetch!(oauth, "google")
    assert Keyword.get(google, :client_id) == "123.apps.googleusercontent.com"
    assert Keyword.get(google, :client_secret) == "desktop-secret"
    assert Keyword.get(google, :redirect_port) == 1455
    refute File.exists?(Store.path())

    contents = File.read!(Path.join(home, "config.toml"))
    assert contents =~ ~s(client_secret = "@keyring")
    refute contents =~ "desktop-secret"

    assert {:ok, "desktop-secret"} =
             FermixTestSupport.SecretWriterStub.get(:google_oauth_client_secret)
  end

  test "set_plugin_secret keychains an api_key plugin credential (§8.2)", %{home: home} do
    checkout = write_api_key_plugin("discord")
    Application.put_env(:fermix_core, :plugins, dev_local: checkout)

    assert {:ok, _snapshot} = Config.set_plugin_secret("discord", "xoxb-secret")

    # resolved into app env for the runtime to read
    assert Config.plugin_secret("discord") == "xoxb-secret"

    # keychained via the writer; sentinel (not plaintext) on disk
    assert {:ok, "xoxb-secret"} =
             FermixTestSupport.SecretWriterStub.get(:discord_plugin_secret)

    contents = File.read!(Path.join(home, "config.toml"))
    assert contents =~ "@keyring"
    refute contents =~ "xoxb-secret"

    # forgetting it returns the plugin to the unset state
    Application.put_env(:fermix_core, :plugins, dev_local: checkout)
    assert {:ok, _snapshot} = Config.forget_plugin_secret("discord")
    assert Config.plugin_secret("discord") == nil
  end

  # At boot a reference whose secret the store did not give back stays in the app
  # env as it was written. It names a secret; it is not one.
  test "a reference the store could not resolve is no secret" do
    for sentinel <- SecretWriter.sentinels() do
      Application.put_env(:fermix_core, :plugin_secrets, %{"discord" => sentinel})

      Application.put_env(:fermix_core, :oauth, %{
        "github" => [client_id: "gh-id", client_secret: sentinel, redirect_port: 1455]
      })

      assert Config.plugin_secret("discord") == nil
      assert Config.oauth_provider("github") == [client_id: "gh-id", redirect_port: 1455]
    end
  end

  test "forget_plugin_secret deletes the keychain item, then drops the reference", %{home: home} do
    checkout = write_api_key_plugin("discord")
    Application.put_env(:fermix_core, :plugins, dev_local: checkout)
    assert {:ok, _snapshot} = Config.set_plugin_secret("discord", "xoxb-secret")

    Application.put_env(:fermix_core, :plugins, dev_local: checkout)
    assert {:ok, _snapshot} = Config.forget_plugin_secret("discord")

    # The credential is gone from the OS store, not merely unreferenced.
    assert {:error, :missing_secret} =
             FermixTestSupport.SecretWriterStub.get(:discord_plugin_secret)

    assert Config.plugin_secret("discord") == nil
    # No dangling `@keyring` sentinel pointing at an item that no longer exists.
    # Scoped to the discord row: a whole-file scan also fails on any unrelated
    # credential another module leaked, which says nothing about this deletion.
    refute File.read!(Path.join(home, "config.toml")) =~ ~r/^discord = .*@keyring/m
  end

  # A forget refused for an outside edit must change nothing: the keychain item
  # used to be deleted before the settings-file guard ran, leaving the
  # `@keyring` reference pointing at nothing for the next start.
  test "a forget refused for an outside edit keeps the keychain item", %{home: home} do
    checkout = write_api_key_plugin("discord")
    Application.put_env(:fermix_core, :plugins, dev_local: checkout)
    assert {:ok, _snapshot} = Config.set_plugin_secret("discord", "xoxb-secret")

    # The write above re-recorded the baseline; recording again empties the
    # restart state's read cache, so the edit below is seen on the next read.
    :ok = RestartState.record_persisted_baseline()
    path = Path.join(home, "config.toml")
    File.write!(path, File.read!(path) <> "\n[fermix_core.memory]\nreview_interval_hours = 12\n")

    Application.put_env(:fermix_core, :plugins, dev_local: checkout)

    assert {:error, {:external_change, _sections}} = Config.forget_plugin_secret("discord")

    assert {:ok, "xoxb-secret"} =
             FermixTestSupport.SecretWriterStub.get(:discord_plugin_secret)
  end

  test "a failed keychain delete leaves the reference intact and reports the error" do
    checkout = write_api_key_plugin("discord")
    Application.put_env(:fermix_core, :plugins, dev_local: checkout)
    assert {:ok, _snapshot} = Config.set_plugin_secret("discord", "xoxb-secret")

    Application.put_env(:fermix_core, :plugins, dev_local: checkout)
    Application.put_env(:fermix_core, :secret_writer, FailingDeleteWriter)

    assert {:error, {:keychain_delete_failed, "FERMIX_PLUGIN_DISCORD", _reason}} =
             Config.forget_plugin_secret("discord")

    # The delete ran while the config still pointed at the credential — drop
    # the reference first and a failed delete would orphan an unnameable secret.
    assert_received {:delete_attempted, {:ok, persisted}}
    assert persisted =~ "plugin_secrets"

    # …and the reference is still there afterwards, for an explicit retry.
    assert Config.plugin_secret("discord") == "xoxb-secret"

    assert {:ok, "xoxb-secret"} =
             FermixTestSupport.SecretWriterStub.get(:discord_plugin_secret)
  end

  # The caller's world decides where a keychain helper runs. A tree-less CLI
  # verb says `supervised: false`; the daemon's callers (the setup page, the
  # app's disconnect) say nothing, so their helpers stay on the supervised host.
  test "a daemon caller's keychain calls stay on the supervised command host" do
    checkout = write_api_key_plugin("discord")
    Application.put_env(:fermix_core, :plugins, dev_local: checkout)
    Application.put_env(:fermix_core, :secret_writer, OptsRecordingWriter)

    assert {:ok, _snapshot} = Config.set_plugin_secret("discord", "xoxb-secret")
    assert_received {:keychain_opts, :put, :discord_plugin_secret, put_opts}
    refute Keyword.has_key?(put_opts, :supervised)

    assert {:ok, _snapshot} = Config.forget_plugin_secret("discord")
    assert_received {:keychain_opts, :delete, :discord_plugin_secret, delete_opts}
    refute Keyword.has_key?(delete_opts, :supervised)
  end

  test "set_plugin_secret refuses a non-api_key plugin" do
    assert {:error, {:not_api_key_plugin, "google_calendar"}} =
             Config.set_plugin_secret("google_calendar", "nope")
  end

  defp write_api_key_plugin(name) do
    checkout = FermixTestSupport.SafeRm.make_tmp_dir!("fermix-config-api-key")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf(checkout) end)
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
        "scopes" => []
      },
      "tools" => [],
      "skills" => []
    }

    File.write!(Path.join(dir, "plugin.json"), Jason.encode!(manifest))
    checkout
  end

  test "stores github, notion, and x oauth client config like google", %{home: home} do
    assert {:ok, _snapshot} =
             Config.set_oauth_provider("github",
               client_id: "gh-client-id",
               client_secret: "gh-client-secret"
             )

    assert {:ok, _snapshot} =
             Config.set_oauth_provider("notion",
               client_id: "n-client-id",
               client_secret: "n-client-secret"
             )

    assert {:ok, _snapshot} =
             Config.set_oauth_provider("x",
               client_id: "x-client-id",
               client_secret: "x-client-secret"
             )

    oauth = Application.get_env(:fermix_core, :oauth)
    assert Keyword.get(Map.fetch!(oauth, "github"), :client_id) == "gh-client-id"
    assert Keyword.get(Map.fetch!(oauth, "notion"), :client_id) == "n-client-id"
    assert Keyword.get(Map.fetch!(oauth, "x"), :client_id) == "x-client-id"

    contents = File.read!(Path.join(home, "config.toml"))
    refute contents =~ "gh-client-secret"
    refute contents =~ "n-client-secret"
    refute contents =~ "x-client-secret"

    assert {:ok, "gh-client-secret"} =
             FermixTestSupport.SecretWriterStub.get(:github_oauth_client_secret)

    assert {:ok, "n-client-secret"} =
             FermixTestSupport.SecretWriterStub.get(:notion_oauth_client_secret)

    assert {:ok, "x-client-secret"} =
             FermixTestSupport.SecretWriterStub.get(:x_oauth_client_secret)
  end

  test "rejects github, notion, x, and slack oauth client config missing fields" do
    assert {:error, {:missing_oauth_client_field, "github", :client_secret}} =
             Config.set_oauth_provider("github", client_id: "gh-client-id")

    assert {:error, {:missing_oauth_client_field, "x", :client_secret}} =
             Config.set_oauth_provider("x", client_id: "x-client-id")

    assert {:error, {:missing_oauth_client_field, "slack", :client_secret}} =
             Config.set_oauth_provider("slack", client_id: "slack-client-id")

    assert {:error, {:missing_oauth_client_field, "notion", :client_id}} =
             Config.set_oauth_provider("notion", client_secret: "n-client-secret")

    assert {:error, {:invalid_oauth_client_type, "notion", "web"}} =
             Config.set_oauth_provider("notion",
               client_type: "web",
               client_id: "n-client-id",
               client_secret: "n-client-secret"
             )

    assert Application.get_env(:fermix_core, :oauth) == %{}
  end

  # Tesla is the one regional provider: its region picks the Fleet API base URL
  # the token exchange must name as `audience`, and its registered redirect URI
  # is a public https bounce page. Both are validated on this write path so a
  # bad value never reaches config.toml.
  describe "set_oauth_provider/2 — the tesla region and redirect URI" do
    @tesla [client_id: "tesla-client-id", client_secret: "tesla-client-secret"]

    test "persists a supported region and the registered redirect URI", %{home: home} do
      assert {:ok, _snapshot} =
               Config.set_oauth_provider(
                 "tesla",
                 @tesla ++
                   [
                     region: "eu",
                     redirect_uri: "https://fermix.ai/api/integrations/tesla/callback"
                   ]
               )

      tesla = Application.get_env(:fermix_core, :oauth) |> Map.fetch!("tesla")
      assert Keyword.get(tesla, :region) == "eu"

      assert Keyword.get(tesla, :redirect_uri) ==
               "https://fermix.ai/api/integrations/tesla/callback"

      contents = File.read!(Path.join(home, "config.toml"))
      assert contents =~ ~s(region = "eu")
      assert contents =~ ~s(redirect_uri = "https://fermix.ai/api/integrations/tesla/callback")
      assert contents =~ ~s(client_secret = "@keyring")
      refute contents =~ "tesla-client-secret"

      assert {:ok, "tesla-client-secret"} =
               FermixTestSupport.SecretWriterStub.get(:tesla_oauth_client_secret)
    end

    # The write path and the definition agree on one region set, so a client
    # saved without a region could never sign in and is refused here instead.
    test "a client config with no region is refused and nothing is written" do
      assert {:error, {:missing_oauth_region, "tesla"}} =
               Config.set_oauth_provider("tesla", @tesla)

      assert {:error, {:missing_oauth_region, "tesla"}} =
               Config.set_oauth_provider("tesla", @tesla ++ [region: "  "])

      assert Application.get_env(:fermix_core, :oauth) == %{}
      refute File.exists?(Path.join(System.fetch_env!("FERMIX_HOME"), "config.toml"))
    end

    test "a region with no Fleet API base URL is refused and nothing is written" do
      assert {:error, {:invalid_oauth_region, "tesla", "apac"}} =
               Config.set_oauth_provider("tesla", @tesla ++ [region: "apac"])

      assert {:error, {:invalid_oauth_region, "tesla", "cn"}} =
               Config.set_oauth_provider("tesla", @tesla ++ [region: "cn"])

      assert Application.get_env(:fermix_core, :oauth) == %{}
      refute File.exists?(Path.join(System.fetch_env!("FERMIX_HOME"), "config.toml"))
    end

    test "every region the registry offers is accepted" do
      for %{id: region} <- OAuthProviders.regions("tesla") do
        assert {:ok, _snapshot} = Config.set_oauth_provider("tesla", @tesla ++ [region: region])

        assert Application.get_env(:fermix_core, :oauth)
               |> Map.fetch!("tesla")
               |> Keyword.get(:region) == region
      end
    end

    test "a non-https redirect URI is refused: Tesla registers public https URIs only" do
      assert {:error,
              {:invalid_oauth_redirect_uri, "tesla", "http://localhost:1461/auth/callback"}} =
               Config.set_oauth_provider(
                 "tesla",
                 @tesla ++
                   [region: "na", redirect_uri: "http://localhost:1461/auth/callback"]
               )

      assert {:error, {:invalid_oauth_redirect_uri, "tesla", "not-a-url"}} =
               Config.set_oauth_provider(
                 "tesla",
                 @tesla ++ [region: "na", redirect_uri: "not-a-url"]
               )

      assert Application.get_env(:fermix_core, :oauth) == %{}
    end

    test "the client fields are still required" do
      assert {:error, {:missing_oauth_client_field, "tesla", :client_secret}} =
               Config.set_oauth_provider("tesla", client_id: "tesla-client-id", region: "na")
    end
  end

  test "rejects non-desktop google oauth client config" do
    assert {:error, {:invalid_oauth_client_type, "google", "web"}} =
             Config.set_oauth_provider("google",
               client_type: "web",
               client_id: "123.apps.googleusercontent.com"
             )

    assert Application.get_env(:fermix_core, :oauth) == %{}
    refute File.exists?(Path.join(System.fetch_env!("FERMIX_HOME"), "config.toml"))
  end

  test "rejects google oauth config without the desktop secret" do
    assert {:error, {:missing_oauth_client_field, "google", :client_secret}} =
             Config.set_oauth_provider("google",
               client_id: "123.apps.googleusercontent.com",
               redirect_port: 1455
             )

    assert Application.get_env(:fermix_core, :oauth) == %{}
    refute File.exists?(Path.join(System.fetch_env!("FERMIX_HOME"), "config.toml"))
  end

  test "rejects unknown plugins without writing config" do
    assert {:error, {:unknown_plugin, "missing"}} = Config.enable("missing")

    assert {:ok, loaded} = ConfigStore.load_runtime_config()
    assert Keyword.get(loaded.fermix_core, :plugins) == []
  end

  describe "plugin settings" do
    setup %{home: home} do
      seed_dev_local_plugin(home)
      :ok
    end

    test "sets a declared config value and persists it under the plugin entry", %{home: home} do
      assert {:ok, _snapshot} =
               Config.set_plugin_setting("vaultdemo", "DEMO_VAULT_PATH", "/tmp/demo-vault")

      assert Config.plugin_settings("vaultdemo") == %{"DEMO_VAULT_PATH" => "/tmp/demo-vault"}

      contents = File.read!(Path.join(home, "config.toml"))
      assert contents =~ "[fermix_core.plugins.vaultdemo]"
      assert contents =~ ~s(DEMO_VAULT_PATH = "/tmp/demo-vault")
    end

    test "refuses an undeclared config key without writing config" do
      assert {:error, {:unknown_config_key, "NOT_DECLARED"}} =
               Config.set_plugin_setting("vaultdemo", "NOT_DECLARED", "value")

      assert {:error, {:unknown_config_key, "GMAIL_VAULT"}} =
               Config.set_plugin_setting("gmail", "GMAIL_VAULT", "value")

      refute File.exists?(Path.join(System.fetch_env!("FERMIX_HOME"), "config.toml"))
    end

    test "refuses unknown plugins and blank values" do
      assert {:error, {:unknown_plugin, "missing"}} =
               Config.set_plugin_setting("missing", "DEMO_VAULT_PATH", "/tmp/demo-vault")

      assert {:error, {:blank_config_value, "DEMO_VAULT_PATH"}} =
               Config.set_plugin_setting("vaultdemo", "DEMO_VAULT_PATH", "   ")
    end

    test "a saved setting survives disable then enable" do
      assert {:ok, _snapshot} =
               Config.set_plugin_setting("vaultdemo", "DEMO_VAULT_PATH", "/tmp/demo-vault")

      assert {:ok, _snapshot} = Config.enable("vaultdemo")
      assert {:ok, _snapshot} = Config.disable("vaultdemo")
      assert {:ok, _snapshot} = Config.enable("vaultdemo")

      assert Config.plugin_settings("vaultdemo") == %{"DEMO_VAULT_PATH" => "/tmp/demo-vault"}

      plugins = Application.get_env(:fermix_core, :plugins)
      assert Keyword.get(plugins, :enabled) == ["vaultdemo"]
      entry = plugins |> Keyword.fetch!(:entries) |> Map.fetch!("vaultdemo")
      refute Keyword.get(entry, :enabled) == false
    end

    # A boolean setting is the tool gate's own spelling: `Status` reads exactly
    # "true", so the writer accepts exactly the two words that gate can mean and
    # refuses everything else rather than persisting a value that silently
    # reads as off.
    test "a boolean setting takes exactly true or false", %{home: home} do
      assert {:ok, _snapshot} = Config.set_plugin_setting("vaultdemo", "DEMO_WAKE", "true")
      assert Config.plugin_settings("vaultdemo") == %{"DEMO_WAKE" => "true"}

      assert {:ok, _snapshot} = Config.set_plugin_setting("vaultdemo", "DEMO_WAKE", "false")
      assert Config.plugin_settings("vaultdemo") == %{"DEMO_WAKE" => "false"}

      contents = File.read!(Path.join(home, "config.toml"))
      assert contents =~ ~s(DEMO_WAKE = "false")
    end

    test "a boolean setting refuses any other spelling without writing config" do
      for value <- ["True", "TRUE", "1", "yes", "on", "/tmp/demo-vault"] do
        assert {:error, {:invalid_config_value, "DEMO_WAKE", :boolean}} =
                 Config.set_plugin_setting("vaultdemo", "DEMO_WAKE", value),
               "#{value} was accepted as a switch"
      end

      refute File.exists?(Path.join(System.fetch_env!("FERMIX_HOME"), "config.toml"))
      assert Config.plugin_settings("vaultdemo") == %{}
    end

    # Clearing keeps the one refusal it always had, and an unwritten switch is
    # simply absent from the injected settings, which is what "off" is.
    test "a blank boolean is refused as blank, and an unset one reads as absent" do
      assert {:error, {:blank_config_value, "DEMO_WAKE"}} =
               Config.set_plugin_setting("vaultdemo", "DEMO_WAKE", "   ")

      assert {:ok, _snapshot} =
               Config.set_plugin_setting("vaultdemo", "DEMO_VAULT_PATH", "/tmp/demo-vault")

      refute Map.has_key?(Config.plugin_settings("vaultdemo"), "DEMO_WAKE")
    end

    # The text entry beside it keeps taking any non-blank string: the kind is a
    # per-entry fact, not a mode the whole plugin switches into.
    test "a text setting beside a boolean one is unrestricted" do
      assert {:ok, _snapshot} = Config.set_plugin_setting("vaultdemo", "DEMO_VAULT_PATH", "true")
      assert {:ok, _snapshot} = Config.set_plugin_setting("vaultdemo", "DEMO_VAULT_PATH", "maybe")

      assert Config.plugin_settings("vaultdemo") == %{"DEMO_VAULT_PATH" => "maybe"}
    end

    test "a setting written before enable round-trips through a TOML reload" do
      assert {:ok, _snapshot} =
               Config.set_plugin_setting("vaultdemo", "DEMO_VAULT_PATH", "/tmp/demo-vault")

      assert {:ok, loaded} = ConfigStore.load_runtime_config()
      :ok = ConfigStore.apply_snapshot(loaded)

      assert Config.plugin_settings("vaultdemo") == %{"DEMO_VAULT_PATH" => "/tmp/demo-vault"}

      # Overwriting after the reload replaces the string-keyed loaded entry.
      assert {:ok, _snapshot} =
               Config.set_plugin_setting("vaultdemo", "DEMO_VAULT_PATH", "/tmp/other-vault")

      assert Config.plugin_settings("vaultdemo") == %{"DEMO_VAULT_PATH" => "/tmp/other-vault"}
    end
  end

  # The three lowercase plumbing keys the Connect selection persists (M27 §7.5).
  # `set_workspace_selection/2`'s write path is exercised end to end in
  # `remote_setup_test.exs`; these pin the rejections, which are the half that
  # must never silently pass.
  describe "workspace selection validation" do
    test "absent profile resolves to the signed default" do
      assert Config.validate_access_profile(profiled_plugin(), nil) == {:ok, "retrieval"}
    end

    test "a declared profile is taken exactly as given" do
      assert Config.validate_access_profile(profiled_plugin(), "capture") == {:ok, "capture"}
    end

    test "any other profile value is invalid configuration, never defaulted" do
      for value <- ["captur", "", "Retrieval", 1, ["retrieval"]] do
        assert {:error, {:invalid_access_profile, "workspacedemo", _detail}} =
                 Config.validate_access_profile(profiled_plugin(), value)
      end
    end

    test "a manifest with no signed default has no profile to fall back to" do
      assert Config.validate_access_profile(unprofiled_plugin(), nil) ==
               {:error, {:no_default_access_profile, "workspacedemo"}}
    end

    test "a workspace id is opaque, bounded, visible ASCII with no whitespace" do
      assert Config.validate_workspace_id("ws_alpha-1") == {:ok, "ws_alpha-1"}
      assert Config.validate_workspace_id(String.duplicate("a", 256)) |> elem(0) == :ok

      for invalid <- ["", "ws alpha", "ws\talpha", "ws\nalpha", "wsé", <<"ws", 0>>] do
        assert {:error, {:invalid_workspace_id, _detail}} = Config.validate_workspace_id(invalid)
      end

      assert {:error, {:invalid_workspace_id, 257}} =
               Config.validate_workspace_id(String.duplicate("a", 257))

      assert Config.validate_workspace_id(nil) == {:error, {:invalid_workspace_id, :not_a_string}}
    end

    # The value itself must not appear in the rejection: it names the operator's
    # own data and a rejection reason is read by logs and UIs.
    test "a rejected workspace id is never echoed back" do
      assert {:error, {:invalid_workspace_id, detail}} =
               Config.validate_workspace_id("secret workspace")

      refute inspect(detail) =~ "secret"
    end

    test "a workspace label is trimmed, control-free, bounded UTF-8" do
      assert Config.validate_workspace_label("  Alpha  ") == {:ok, "Alpha"}
      # Display-only: an unnamed workspace is a display problem, not a config error.
      assert Config.validate_workspace_label("   ") == {:ok, ""}
      assert Config.validate_workspace_label("Épée 🗡") == {:ok, "Épée 🗡"}

      assert Config.validate_workspace_label("Alpha\a") ==
               {:error, {:invalid_workspace_label, :control}}

      # C1 controls too — what a naive `[[:cntrl:]]` check misses. Interior,
      # because a trailing U+0085 is Unicode whitespace and is legitimately
      # trimmed away before the check.
      assert Config.validate_workspace_label("Al\u0085pha") ==
               {:error, {:invalid_workspace_label, :control}}

      assert Config.validate_workspace_label(<<0xFF, 0xFE>>) ==
               {:error, {:invalid_workspace_label, :not_utf8}}

      assert {:error, {:invalid_workspace_label, 129}} =
               Config.validate_workspace_label(String.duplicate("a", 129))

      assert Config.validate_workspace_label(nil) ==
               {:error, {:invalid_workspace_label, :not_a_string}}
    end
  end

  defp profiled_plugin do
    %{
      unprofiled_plugin()
      | tool_profiles: [
          %{"name" => "retrieval", "default" => true},
          %{"name" => "capture", "default" => false}
        ]
    }
  end

  defp unprofiled_plugin do
    %FermixCore.Plugins.Plugin{
      schema_version: 2,
      name: "workspacedemo",
      display_name: "Workspace Demo",
      description: "d",
      category: "productivity",
      version: "1.0.0",
      default_enabled?: false,
      auth: %{type: :api_key},
      tools: [],
      skills: [],
      path: "/tmp/workspacedemo/plugin.json"
    }
  end

  # A dev_local plugin with a manifest `config` block — the registry seam that
  # needs no install pipeline (dist fixtures) inside this config-focused suite.
  defp seed_dev_local_plugin(home) do
    plugin_dir = Path.join([home, "dev-plugins", "vaultdemo"])
    File.mkdir_p!(plugin_dir)

    manifest = %{
      "schema_version" => 2,
      "name" => "vaultdemo",
      "display_name" => "Vault Demo",
      "description" => "vaultdemo test plugin",
      "category" => "notes",
      "version" => "1.0.0",
      "plugin_api" => 2,
      "min_core_version" => "0.1.0",
      "auth" => %{"type" => "none"},
      "config" => [
        %{"key" => "DEMO_VAULT_PATH", "prompt" => "Path to your vault", "required" => true},
        %{
          "key" => "DEMO_WAKE",
          "prompt" => "Allow waking",
          "required" => false,
          "kind" => "boolean"
        }
      ],
      "tools" => []
    }

    File.write!(Path.join(plugin_dir, "plugin.json"), Jason.encode!(manifest))
    Application.put_env(:fermix_core, :plugins, dev_local: Path.join(home, "dev-plugins"))
  end

  defp restore_secret_writer(nil), do: Application.delete_env(:fermix_core, :secret_writer)
  defp restore_secret_writer(value), do: Application.put_env(:fermix_core, :secret_writer, value)
end
