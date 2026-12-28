defmodule FermixCore.Management.SecretsTest do
  @moduledoc """
  `secret.set` and `secret.clear` (M34 native setup §7.4).

  The two properties worth proving are the ones that were silently wrong before
  this method existed: a stored key has to be READABLE afterwards, which means
  the reference has to land beside the keyring item, and a rotation into an
  unreadable keyring has to fail loud rather than report success while the old
  value survives.
  """

  use ExUnit.Case, async: false

  alias FermixCore.Auth.AnthropicLogin
  alias FermixCore.Auth.Store, as: AuthStore
  alias FermixCore.Auth.TokenSupervisor
  alias FermixCore.Management.Secrets
  alias FermixCore.Plugins.Config, as: PluginConfig
  alias FermixCore.Providers.PrimaryConfig
  alias FermixCore.Providers.Selection
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Setup.RestartState
  alias FermixCore.Setup.SecretStore
  alias FermixCore.Setup.SecretWriter
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.SecretWriterStub
  alias FermixTestSupport.UnavailableSecretWriter

  # Every app-env key a test here can dirty. `:plugin_secrets` and `:oauth` are
  # on the list because the prefixed-id family writes through to them: a stored
  # `plugin:agentmail` token or a google `client_secret` that outlives this module
  # reaches every later module that asks whether a plugin is credentialed.
  @core_keys [
    :providers,
    :tools,
    :transcription,
    :meetings,
    :secret_writer,
    :plugin_secrets,
    :oauth
  ]

  setup {FermixTestSupport.AppSettings, :restore_on_exit}

  setup do
    home = System.get_env("FERMIX_HOME")
    core = Map.new(@core_keys, fn key -> {key, Application.get_env(:fermix_core, key)} end)
    telegram = Application.get_env(:fermix_channels, :telegram)

    Application.put_env(:fermix_core, :secret_writer, SecretWriterStub)
    SecretWriterStub.reset()

    tmp = SafeRm.make_tmp_dir!("management_secrets_home")
    System.put_env("FERMIX_HOME", tmp)
    :ok = RestartState.record_persisted_baseline()

    on_exit(fn ->
      :ok = TokenSupervisor.stop_profile(AuthStore.profile(:anthropic))
      Enum.each(core, fn {key, value} -> restore(:fermix_core, key, value) end)
      restore(:fermix_channels, :telegram, telegram)
      SecretWriterStub.reset()

      case home do
        nil -> System.delete_env("FERMIX_HOME")
        value -> System.put_env("FERMIX_HOME", value)
      end

      SafeRm.rm_rf!(tmp)
      :ok = RestartState.record_persisted_baseline()
    end)

    %{home: tmp}
  end

  describe "storing a secret" do
    # The half that used to be missed: a write that stored the item alone would
    # report the key present and never load it, leaving the provider
    # unconfigured while the pane said otherwise.
    test "the value reaches the keyring and the reference reaches the settings file", %{
      home: home
    } do
      Application.put_env(:fermix_core, :providers, openai: [])

      assert {:ok, view} = Secrets.set("openai_api_key", "sk-live")

      assert view["id"] == "openai_api_key"
      assert view["present"]
      assert SecretWriter.get(:openai_api_key) == {:ok, "sk-live"}
      assert File.read!(Path.join(home, "config.toml")) =~ SecretWriter.sentinel()
      refute File.read!(Path.join(home, "config.toml")) =~ "sk-live"

      assert Selection.configured?(
               :openai,
               Application.get_env(:fermix_core, :providers)[:openai]
             )
    end

    test "the result carries the restart state and never the value" do
      assert {:ok, view} = Secrets.set("openai_api_key", "sk-live")

      assert %{"required" => _required, "reasons" => _reasons} = view["restart"]
      assert Map.keys(view) |> Enum.sort() == ~w(environment_override id present restart)
      refute inspect(view) =~ "sk-live"
    end

    # config/runtime.exs layers a nonblank MISTRAL_API_KEY over the stored key
    # at every start, so storing one does not make it the key in use. The
    # result names the variable instead of reporting a plain success.
    test "names the variable this daemon uses instead of the value it stored" do
      Application.put_env(:fermix_core, :providers, mistral: [])

      with_env("MISTRAL_API_KEY", "proxy-managed", fn ->
        assert {:ok, stored} = Secrets.set("mistral_api_key", "sk-stored")
        assert stored["present"]
        assert stored["environment_override"] == "MISTRAL_API_KEY"

        assert {:ok, cleared} = Secrets.clear("mistral_api_key")
        assert cleared["environment_override"] == "MISTRAL_API_KEY"
      end)
    end

    test "carries a null override when the stored value is the one in use" do
      Application.put_env(:fermix_core, :providers, mistral: [])

      with_env("MISTRAL_API_KEY", nil, fn ->
        assert {:ok, stored} = Secrets.set("mistral_api_key", "sk-stored")
        assert Map.fetch(stored, "environment_override") == {:ok, nil}
      end)
    end

    # TELEGRAM_BOT_TOKEN only labels the stored item; nothing reads it from the
    # environment, so an exported one is not reported as overriding anything.
    test "a variable that only labels the stored item is not an override" do
      with_env("TELEGRAM_BOT_TOKEN", "9:from-the-shell", fn ->
        assert {:ok, stored} = Secrets.set("telegram_bot_token", "1:abc")
        assert stored["environment_override"] == nil
      end)
    end

    test "a channel token lands in its own channel block" do
      assert {:ok, %{"present" => true}} = Secrets.set("telegram_bot_token", "1:abc")

      assert value_at([:fermix_channels, :telegram, :bot_token]) == "1:abc"
      assert SecretWriter.get(:telegram_bot_token) == {:ok, "1:abc"}
    end

    # A save runs the whole pipeline every sibling writer runs, including the
    # env-only drop, or a key the shell supplied would be persisted as plaintext
    # by a write that was about a different key.
    test "a value supplied only by the environment is not persisted by an unrelated write", %{
      home: home
    } do
      Application.put_env(:fermix_core, :providers, openai: [api_key: "sk-from-the-shell"])

      assert {:ok, _view} = Secrets.set("telegram_bot_token", "1:abc")

      contents = File.read!(Path.join(home, "config.toml"))
      refute contents =~ "sk-from-the-shell"
    end
  end

  describe "forgetting a secret" do
    # The runtime has to stop using it, not only the file: `apply_snapshot/2`
    # merges, so a forget that rewrote the document alone would leave the value
    # in application environment until a restart.
    test "removes the keyring item, the reference, and the value in force", %{home: home} do
      assert {:ok, %{"present" => true}} = Secrets.set("openai_api_key", "sk-live")

      assert {:ok, view} = Secrets.clear("openai_api_key")

      refute view["present"]
      assert SecretWriter.get(:openai_api_key) == {:error, :missing_secret}
      refute File.read!(Path.join(home, "config.toml")) =~ SecretWriter.sentinel()
      assert value_at([:fermix_core, :providers, :openai, :api_key]) == nil
    end
  end

  describe "refusals" do
    test "an id this daemon does not store is refused by name" do
      assert {:error, {:invalid_params, "id", sentence}} = Secrets.set("not_a_secret", "x")
      assert sentence =~ "no secret by that name"
    end

    test "an empty value is refused rather than stored as a blank credential" do
      assert {:error, {:invalid_params, "value", _sentence}} = Secrets.set("openai_api_key", "")
    end

    test "a value above the published ceiling is refused" do
      oversized = String.duplicate("x", 8_193)

      assert {:error, {:invalid_params, "value", sentence}} =
               Secrets.set("openai_api_key", oversized)

      assert sentence =~ "8192"
    end

    # The operator typed a new credential. Reporting success while the keyring
    # refused would leave the old value in force with nothing saying so.
    test "a keyring that cannot be written fails loud with a published reason" do
      Application.put_env(:fermix_core, :secret_writer, UnavailableSecretWriter)

      assert {:error, {:secret_store_failed, "openai_api_key", reason}} =
               Secrets.set("openai_api_key", "sk-live")

      assert reason in ~w(unavailable locked timeout)
    end

    test "a write refuses while the settings file has changed outside Fermix", %{home: home} do
      File.write!(Path.join(home, "config.toml"), """
      [fermix_core.memory]
      review_interval_hours = 12
      """)

      assert {:error, {:external_change, _sections}} = Secrets.set("openai_api_key", "sk-live")
    end

    # The refusal is the whole answer, so the CLI's "nothing was saved" is true.
    # The store used to be written before the guard ran: a refused rotation
    # still replaced the stored key, which the next start then loaded.
    # Seeded rather than stored through `set/2`: a write re-records the restart
    # state, whose one-second read cache would then hide the outside edit.
    test "a write refused for an outside edit leaves the stored value as it was", %{home: home} do
      :ok = SecretWriterStub.put(:openai_api_key, "sk-old")
      write_outside_edit(home)

      assert {:error, {:external_change, _sections}} = Secrets.set("openai_api_key", "sk-new")
      assert SecretWriter.get(:openai_api_key) == {:ok, "sk-old"}
    end

    # The banner read caches its answer for a second. A write decided from that
    # cache passed an outside edit made inside the window: the key was stored
    # and the commit then saved over the edit.
    test "a primed restart-state cache does not let a write pass an outside edit", %{home: home} do
      :ok = SecretWriterStub.put(:openai_api_key, "sk-old")
      assert RestartState.config_state() == :clear
      write_outside_edit(home)

      assert {:error, {:external_change, _sections}} = Secrets.set("openai_api_key", "sk-new")
      assert SecretWriter.get(:openai_api_key) == {:ok, "sk-old"}
      assert File.read!(Path.join(home, "config.toml")) =~ "review_interval_hours = 12"
    end

    test "a forget refused for an outside edit keeps the stored value", %{home: home} do
      :ok = SecretWriterStub.put(:openai_api_key, "sk-old")
      write_outside_edit(home)

      assert {:error, {:external_change, _sections}} = Secrets.clear("openai_api_key")
      assert SecretWriter.get(:openai_api_key) == {:ok, "sk-old"}
    end

    test "a setup token forget refused for an outside edit keeps the token", %{home: home} do
      assert {:ok, _entry} = AnthropicLogin.store_setup_token("sk-ant-oat-kept")
      write_outside_edit(home)

      assert {:error, {:external_change, _sections}} = Secrets.clear("anthropic_setup_token")
      assert {:ok, %{auth_mode: "setup_token"}} = AuthStore.read(AuthStore.profile(:anthropic))
    end

    test "a setup token refused for an outside edit is not stored", %{home: home} do
      write_outside_edit(home)

      assert {:error, {:external_change, _sections}} =
               Secrets.set("anthropic_setup_token", "sk-ant-oat-refused")

      assert {:error, _absent} = AuthStore.read(AuthStore.profile(:anthropic))
    end
  end

  test "every published id is a registry key, so a client can enumerate them" do
    assert "openai_api_key" in Secrets.ids()
    assert "telegram_bot_token" in Secrets.ids()
    assert Secrets.ids() == Enum.uniq(Secrets.ids())
  end

  # The integrations surface addresses two families by prefix rather than by the
  # registry key behind them, and both land on the same keychain-first write:
  # routing them through `Plugins.Config` instead would rotate into a locked
  # keychain and report success while the old value survived.
  describe "the prefixed id families" do
    test "a plugin's own token stores under the plugin's registered key", %{home: home} do
      Application.put_env(:fermix_core, :plugin_secrets, %{})

      assert {:ok, view} = Secrets.set("plugin:agentmail", "agentmail-token")

      assert view["id"] == "plugin:agentmail"
      assert view["present"]
      assert SecretWriter.get(:agentmail_plugin_secret) == {:ok, "agentmail-token"}
      assert PluginConfig.plugin_secret("agentmail") == "agentmail-token"

      persisted = File.read!(Path.join(home, "config.toml"))
      assert persisted =~ SecretWriter.sentinel()
      refute persisted =~ "agentmail-token"
    end

    test "a sign-in client's secret stores under the provider's registered key", %{home: home} do
      assert {:ok, view} = Secrets.set("oauth_client:google", "client-secret")

      assert view["id"] == "oauth_client:google"
      assert view["present"]
      assert SecretWriter.get(:google_oauth_client_secret) == {:ok, "client-secret"}
      assert Keyword.get(PluginConfig.oauth_provider("google"), :client_secret) == "client-secret"
      refute File.read!(Path.join(home, "config.toml")) =~ "client-secret"
    end

    test "clearing one forgets the keyring item and then the reference" do
      assert {:ok, _stored} = Secrets.set("plugin:agentmail", "agentmail-token")
      assert {:ok, view} = Secrets.clear("plugin:agentmail")

      refute view["present"]
      assert {:error, _absent} = SecretWriter.get(:agentmail_plugin_secret)
      assert PluginConfig.plugin_secret("agentmail") in [nil, ""]
    end

    test "a plugin with no registered token slot is refused by name" do
      assert {:error, {:invalid_params, "id", sentence}} = Secrets.set("plugin:gmail", "x")
      assert sentence == "This plugin stores no token of its own."
    end

    test "a provider with no sign-in client is refused by name" do
      assert {:error, {:invalid_params, "id", sentence}} = Secrets.set("oauth_client:linear", "x")
      assert sentence == "This daemon has no sign-in client for that."
    end

    test "both families are enumerable beside the registry keys" do
      assert "plugin:agentmail" in Secrets.ids()
      assert "oauth_client:google" in Secrets.ids()
      assert Secrets.ids() == Enum.uniq(Secrets.ids())
    end
  end

  # Anthropic's second way in (M34 native setup §7.3/§7.4). It is not a keychain
  # write and not a `SecretPaths` path: a `claude setup-token` value is a
  # long-lived subscription credential that lives in the auth store.
  describe "anthropic_setup_token" do
    test "storing one selects the route that reads it and reports it present" do
      assert {:ok, view} = Secrets.set("anthropic_setup_token", "sk-ant-oat-live")

      assert view["id"] == "anthropic_setup_token"
      assert view["present"]
      assert Map.fetch(view, "environment_override") == {:ok, nil}

      assert {:ok, entry} = AuthStore.read(AuthStore.profile(:anthropic))
      assert entry.auth_mode == "setup_token"

      # Stored is not enough: the route has to select it, or the runtime never
      # calls the credential the operator just added.
      assert Keyword.get(provider_block(:anthropic), :auth_mode) == :oauth
      assert Selection.configured?(:anthropic, provider_block(:anthropic))
    end

    # The whole point of the id: it is a connect, so on a fresh home it clears
    # the provider gate rather than leaving the compiled-in default primary.
    test "storing one on a fresh home makes Anthropic primary" do
      assert {:ok, _view} = Secrets.set("anthropic_setup_token", "sk-ant-oat-live")

      assert PrimaryConfig.primary() == {:ok, :anthropic}
    end

    test "the token never reaches the settings file", %{home: home} do
      assert {:ok, _view} = Secrets.set("anthropic_setup_token", "sk-ant-oat-live")

      refute File.read!(Path.join(home, "config.toml")) =~ "sk-ant-oat-live"
    end

    test "clearing one forgets it and reverts the route" do
      assert {:ok, _stored} = Secrets.set("anthropic_setup_token", "sk-ant-oat-live")
      assert {:ok, view} = Secrets.clear("anthropic_setup_token")

      refute view["present"]
      assert {:error, _absent} = AuthStore.read(AuthStore.profile(:anthropic))
      assert Keyword.get(provider_block(:anthropic), :auth_mode) == :api_key
    end

    # Same rule as every other clear: the postcondition already holds.
    test "clearing one that was never stored succeeds" do
      assert {:ok, view} = Secrets.clear("anthropic_setup_token")

      refute view["present"]
    end

    test "an empty token is refused by field" do
      assert {:error, {:invalid_params, "value", sentence}} =
               Secrets.set("anthropic_setup_token", "")

      assert sentence == "A secret cannot be empty."
    end

    test "it is enumerable beside the registry keys" do
      assert "anthropic_setup_token" in Secrets.ids()
      assert Secrets.ids() == Enum.uniq(Secrets.ids())
    end
  end

  describe "the published contract" do
    # Storing a boot-bound key is itself the restart reason, so the reason list
    # this case compares is seeded by this case rather than by whichever one ran
    # before it.
    test "the set and clear fixtures carry the shape the writer returns" do
      assert {:ok, stored} = Secrets.set("openai_api_key", "sk-live")
      assert stored["restart"]["reasons"] != []
      assert shape(stored) == shape(fixture_result("secret.set"))

      assert {:ok, cleared} = Secrets.clear("openai_api_key")
      assert shape(cleared) == shape(fixture_result("secret.clear"))
    end
  end

  defp fixture_result(method) do
    :fermix_core
    |> Application.app_dir("priv/management/fixtures/success.jsonl")
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
    |> Enum.find(&(&1["method"] == method))
    |> get_in(["response", "result"])
  end

  defp shape(value) when is_map(value), do: Map.new(value, fn {k, v} -> {k, shape(v)} end)
  defp shape([]), do: []
  defp shape([head | _rest]), do: [shape(head)]
  defp shape(_value), do: :scalar

  defp value_at(path),
    do: SecretStore.get_snapshot_value(ConfigStore.current_snapshot(), path)

  defp provider_block(provider) do
    Application.get_env(:fermix_core, :providers, []) |> Keyword.get(provider, [])
  end

  defp write_outside_edit(home) do
    path = Path.join(home, "config.toml")
    existing = if File.exists?(path), do: File.read!(path), else: ""
    File.write!(path, existing <> "\n[fermix_core.memory]\nreview_interval_hours = 12\n")
  end

  # The variable is this VM's own environment, which the daemon code reads; the
  # module is sync, so nothing else observes it while a case holds it.
  defp with_env(name, value, fun) do
    previous = System.get_env(name)
    put_or_delete_env(name, value)

    try do
      fun.()
    after
      put_or_delete_env(name, previous)
    end
  end

  defp put_or_delete_env(name, nil), do: System.delete_env(name)
  defp put_or_delete_env(name, value), do: System.put_env(name, value)

  defp restore(app, key, nil), do: Application.delete_env(app, key)
  defp restore(app, key, value), do: Application.put_env(app, key, value)
end
