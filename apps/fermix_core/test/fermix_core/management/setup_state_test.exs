defmodule FermixCore.Management.SetupStateTest do
  @moduledoc """
  The `setup.state.get` projection (M34 native setup §7.3).

  Sources are injected, never rendered results, so the projection under test is
  the daemon's own. Application environment is established in `setup` and
  restored in `on_exit`: every field here is derived from global state.
  """

  use ExUnit.Case, async: false

  alias FermixCore.Auth.Store, as: AuthStore
  alias FermixCore.Management.Settings
  alias FermixCore.Management.SetupState
  alias FermixCore.Providers.Descriptor
  alias FermixCore.Providers.ModelCatalog
  alias FermixCore.Readiness
  alias FermixCore.Setup.SecretWriter
  alias FermixTestSupport.CountingSecretWriter
  alias FermixTestSupport.SafeRm

  @core_keys [:providers, :personalization, :profile, :realtime, :computer_use, :computer_history]

  setup {FermixTestSupport.AppSettings, :restore_on_exit}

  setup do
    core = Map.new(@core_keys, fn key -> {key, Application.get_env(:fermix_core, key)} end)
    telegram = Application.get_env(:fermix_channels, :telegram)
    mobile = Application.get_env(:fermix_channels, :mobile)
    imessage = Application.get_env(:fermix_channels, :imessage)

    on_exit(fn ->
      Enum.each(core, fn {key, value} -> restore(:fermix_core, key, value) end)
      restore(:fermix_channels, :telegram, telegram)
      restore(:fermix_channels, :mobile, mobile)
      restore(:fermix_channels, :imessage, imessage)
    end)

    :ok
  end

  test "answers every field the contract requires, and nothing more" do
    report = SetupState.report(sources())

    assert Enum.sort(Map.keys(report)) == [
             "channels",
             "coexistence",
             "features",
             "personalization",
             "profile",
             "providers",
             "readiness",
             "restart"
           ]
  end

  test "a readiness failure carries the fields a surface routes on" do
    report = SetupState.report(sources())

    assert [failure] = report["readiness"]["failures"]
    assert failure["component"] == "provider:anthropic"
    assert failure["gating"] == true
    assert failure["pane"] == "providers"
    assert failure["detail_key"] == "provider:missing_credentials:anthropic"
    # Each surface keeps its own words for this key, so the engine's are null.
    assert Map.fetch!(failure, "sentence") == nil
  end

  # M97 §6.4: off a Mac the iMessage rows say what only the engine knows,
  # which Mac of the home carries Messages, so each publishes the engine's
  # sentence beside its key; a row of another kind publishes none.
  test "an iMessage row publishes the engine's sentence, naming the Mac that carries Messages" do
    Application.put_env(:fermix_channels, :imessage, enabled: true, owner_user_id: "+15551234567")
    studio = %{device_id: "d-7", name: "studio Mac", connected: false}

    carriers = [
      {:computer, studio},
      {:conflict, [%{studio | connected: true}, %{device_id: "d-8", name: "loft Mac"}]},
      :none
    ]

    for carrier <- carriers do
      readiness = fn -> Readiness.report(macos?: false, imessage_carrier: carrier) end
      failures = SetupState.report(Keyword.put(sources(), :readiness, readiness))["readiness"]

      {imessage, others} =
        Enum.split_with(failures["failures"], &(&1["component"] == "channel:imessage"))

      assert [%{"detail_key" => "channel:imessage:" <> _cause, "sentence" => sentence}] = imessage

      assert {_key, ^sentence} =
               List.keyfind(Readiness.published_actions(), hd(imessage)["detail_key"], 0)

      assert Enum.all?(others, &(Map.fetch!(&1, "sentence") == nil))
    end

    away = fn -> Readiness.report(macos?: false, imessage_carrier: {:computer, studio}) end
    [row] = imessage_failures(SetupState.report(Keyword.put(sources(), :readiness, away)))
    assert row["sentence"] == "studio Mac, the Mac that carries Messages, is asleep or offline."
  end

  # The app never composes a restart sentence; it renders the daemon's.
  test "a restart reason carries the daemon's own sentence" do
    report = SetupState.report(sources())

    assert report["restart"]["required"] == true
    assert [%{"section" => "providers", "sentence" => sentence}] = report["restart"]["reasons"]
    assert sentence == "Provider settings changed."
  end

  test "one provider row per descriptor, in descriptor order" do
    report = SetupState.report(sources())

    ids = Enum.map(report["providers"], & &1["id"])
    assert ids == Enum.map(Descriptor.ids(), &Atom.to_string/1)
  end

  test "a provider row publishes every field the contract requires" do
    report = SetupState.report(sources())
    [row | _rest] = report["providers"]

    assert Enum.sort(Map.keys(row)) == [
             "account_label",
             "auth_mode",
             "auth_modes",
             "configured",
             "default_model",
             "fast",
             "id",
             "label",
             "present_key",
             "primary",
             "reasoning_effort",
             "token_state"
           ]
  end

  # A sign-in that has just completed has chosen no model, and the row must
  # still name the one the daemon will call: the config value where there is
  # one, the catalog default until then. Never null.
  test "a provider row names the model in force" do
    Application.put_env(:fermix_core, :providers, anthropic: [default_model: "claude-opus-5"])
    report = SetupState.report(sources())
    rows = Map.new(report["providers"], &{&1["id"], &1})

    assert rows["anthropic"]["default_model"] == "claude-opus-5"

    for descriptor <- Descriptor.all(), descriptor.id != :anthropic do
      assert rows[Atom.to_string(descriptor.id)]["default_model"] ==
               ModelCatalog.default_model_for(descriptor.id)
    end
  end

  test "a provider with no configured auth mode falls back to its descriptor default" do
    Application.put_env(:fermix_core, :providers, [])

    report = SetupState.report(sources())
    row = Enum.find(report["providers"], &(&1["id"] == "anthropic"))

    assert row["auth_modes"] == ["api_key", "oauth"]
    assert row["auth_mode"] == "api_key"
  end

  # Presence is the key itself in the live settings, never "the keychain holds an
  # item" nor the reference to one: a reference still there after boot is a key
  # the store did not give back, which nothing can use.
  test "a key counts as set up once the runtime holds it, not by the reference to one" do
    Application.put_env(:fermix_core, :providers,
      openai: [api_key: "sk-invented"],
      xai: [api_key: SecretWriter.sentinel()]
    )

    rows = provider_rows(sources())

    assert rows["openai"]["present_key"] == true
    assert rows["xai"]["present_key"] == false
    assert rows["anthropic"]["present_key"] == false

    assert rows["openai"]["configured"] == true
    assert rows["xai"]["configured"] == false
  end

  # "expired" is what a surface shows as a sign-in to renew by hand, so it is
  # said only where the daemon cannot renew it itself.
  describe "token_state" do
    setup do
      home = System.get_env("FERMIX_HOME")
      tmp = SafeRm.make_tmp_dir!("setup_state_token")
      System.put_env("FERMIX_HOME", tmp)

      on_exit(fn ->
        case home do
          nil -> System.delete_env("FERMIX_HOME")
          value -> System.put_env("FERMIX_HOME", value)
        end

        SafeRm.rm_rf!(tmp)
      end)

      :ok
    end

    test "a sign-in waiting for its next refresh is valid" do
      store_sign_in(expires_in: -60, refresh_token: "RT")
      assert token_state() == "valid"

      store_sign_in(expires_in: 3600, refresh_token: "RT")
      assert token_state() == "valid"
    end

    test "one that ran out with nothing to renew it is expired" do
      store_sign_in(expires_in: -60, refresh_token: nil)
      assert token_state() == "expired"

      store_sign_in(expires_in: 3600, refresh_token: nil)
      assert token_state() == "valid"
    end

    test "one whose refresh was refused for good is expired, whatever its clock says" do
      for status <- ["reauthorization_required", "client_rejected"] do
        store_sign_in(expires_in: 3600, refresh_token: "RT", status: status)
        assert token_state() == "expired"
      end
    end

    defp token_state do
      provider_rows(Keyword.delete(sources(), :accounts))["anthropic"]["token_state"]
    end

    defp store_sign_in(opts) do
      :ok =
        AuthStore.write(AuthStore.profile(:anthropic), %{
          auth_mode: "oauth",
          tokens: %{access_token: "AT", refresh_token: opts[:refresh_token]},
          expires_at: DateTime.add(DateTime.utc_now(), opts[:expires_in], :second),
          last_refresh: nil,
          status: Keyword.get(opts, :status, "ready")
        })
    end
  end

  test "one channel row per readiness channel, and a disabled one has no status or mode" do
    Application.put_env(:fermix_channels, :telegram, enabled: false)

    # iMessage has a row only where a Mac is (the test below).
    report = SetupState.report(Keyword.put(sources(), :macos?, true))

    assert Enum.map(report["channels"], & &1["name"]) ==
             Enum.map(Readiness.channels(), &Atom.to_string/1) ++ ["mobile"]

    telegram = Enum.find(report["channels"], &(&1["name"] == "telegram"))
    assert telegram["enabled"] == false
    assert telegram["status"] == nil
    assert telegram["mode"] == nil
  end

  # A channel listed here with no section behind it is a row that does nothing.
  test "lists iMessage exactly where the settings publish its section" do
    studio = %FermixCore.Computers.Computer{
      device_id: "d-1",
      name: "studio Mac",
      platform: :macos
    }

    homes = [
      {[macos?: false, computers: []], [enabled: false], false},
      {[macos?: false, computers: [studio]], [enabled: false], true},
      {[macos?: false, computers: []], [enabled: true], true},
      {[macos?: true], [enabled: false], true}
    ]

    for {host, section, listed?} <- homes do
      Application.put_env(:fermix_channels, :imessage, section)
      row = imessage_row(SetupState.report(Keyword.merge(sources(), host)))
      sections = Enum.map(Settings.sections(host), & &1.id)

      assert is_map(row) == listed?, inspect({host, section})
      assert "channels.imessage" in sections == listed?, inspect({host, section})
    end
  end

  test "an enabled channel with no credentials reports setup_required" do
    Application.put_env(:fermix_channels, :telegram, enabled: true, mode: :polling)

    report = SetupState.report(sources())
    telegram = Enum.find(report["channels"], &(&1["name"] == "telegram"))

    assert telegram["enabled"] == true
    assert telegram["configured"] == false
    assert telegram["status"] == "setup_required"
    assert telegram["mode"] == "polling"
  end

  # M54: configured is the owner, because the recipient policy the helper
  # confirms is built from it (the helper derives the account); the transport
  # is the registry's, so its mode is not read from a file.
  test "the iMessage row needs its owner, and its mode is fixed" do
    Application.put_env(:fermix_channels, :imessage, enabled: true)

    half = imessage_row(SetupState.report(sources()))
    assert %{"enabled" => true, "configured" => false, "status" => "setup_required"} = half
    assert half["mode"] == "subprocess"

    Application.put_env(:fermix_channels, :imessage, enabled: true, owner_user_id: "+15551234567")

    assert %{"configured" => true, "status" => "ok"} = imessage_row(SetupState.report(sources()))
  end

  # The phone channel has no credential to be missing, so it is always
  # configured, and it has one transport, so its mode is not read from a file.
  test "the phone channel row follows its own switch and is always configured" do
    Application.delete_env(:fermix_channels, :mobile)

    off = mobile_row(SetupState.report(sources()))

    assert off == %{
             "name" => "mobile",
             "enabled" => false,
             "configured" => true,
             "status" => nil,
             "mode" => nil
           }

    Application.put_env(:fermix_channels, :mobile, enabled: true, port: 4031)

    on = mobile_row(SetupState.report(sources()))

    assert on == %{
             "name" => "mobile",
             "enabled" => true,
             "configured" => true,
             "status" => "ok",
             "mode" => "listener"
           }
  end

  test "personalization reports presence only, never a value" do
    Application.put_env(:fermix_core, :personalization, user_name: "Sam", timezone: "")

    report = SetupState.report(sources())

    assert report["personalization"] == %{
             "present" => %{
               "user_name" => true,
               "timezone" => false,
               "communication_style" => false
             }
           }
  end

  test "computer history reports enabled, installed and ready separately" do
    report = SetupState.report(sources())

    assert report["features"]["computer_history"] == %{
             "enabled" => false,
             "installed" => false,
             "ready" => false
           }
  end

  # M97 stage 4: ready needs a recorder on this system (its paired helper's
  # word, `ComputerHistory.recorder?/1`), not a Mac: a Linux computer records.
  test "computer history is ready exactly where this system has a recorder" do
    Application.put_env(:fermix_core, :computer_history, enabled: true)

    ready = fn recorder? ->
      sources()
      |> Keyword.merge(
        sidecar_installed?: fn -> true end,
        history_store_open?: fn -> true end,
        history_recorder?: fn -> recorder? end
      )
      |> SetupState.report()
      |> get_in(["features", "computer_history", "ready"])
    end

    assert ready.(true)
    refute ready.(false)
  end

  test "coexistence carries the unit scope and the config state word" do
    report = SetupState.report(sources())

    assert report["coexistence"]["legacy_service_unit"] == %{
             "present" => true,
             "scope" => "user",
             "path" => "/tmp/unit.plist"
           }

    assert report["coexistence"]["config_state"] == "clear"
    assert report["coexistence"]["secret_acl_restricted"] == %{"present" => false, "keys" => []}
  end

  test "an unreadable settings file is a state, not a crash" do
    report =
      SetupState.report(
        Keyword.put(sources(), :config_state, fn -> {:config_unreadable, "line 14"} end)
      )

    assert report["coexistence"]["config_state"] == "config_unreadable"
  end

  # The result crosses the socket and is logged and exported, so no credential
  # may appear anywhere in it, at any depth.
  test "no secret value appears anywhere in the result" do
    Application.put_env(:fermix_core, :providers, openai: [api_key: "sk-live-should-never-leak"])

    encoded = Jason.encode!(SetupState.report(sources()))

    refute encoded =~ "sk-live-should-never-leak"
  end

  # The polled read must take no keychain subprocess at all: on the exact
  # population `secret_acl_restricted` names, a read raises the macOS allow
  # dialog, so a probe on this path would prompt once per stored secret every
  # time a setup surface refreshed. No source is injected here — injecting one
  # is what hid this from the suite in the first place.
  describe "the polled read against the real sources" do
    setup do
      home = System.get_env("FERMIX_HOME")
      writer = Application.get_env(:fermix_core, :secret_writer)
      tmp = SafeRm.make_tmp_dir!("setup_state_no_shell_out")

      File.write!(Path.join(tmp, "config.toml"), """
      [fermix_core.providers.openai]
      api_key = "@keyring"

      [fermix_core.tools]
      tavily_api_key = "@keyring"

      [fermix_channels.telegram]
      bot_token = "@keyring"
      """)

      System.put_env("FERMIX_HOME", tmp)
      Application.put_env(:fermix_core, :secret_writer, CountingSecretWriter)
      CountingSecretWriter.watch()

      on_exit(fn ->
        restore(:fermix_core, :secret_writer, writer)

        case home do
          nil -> System.delete_env("FERMIX_HOME")
          value -> System.put_env("FERMIX_HOME", value)
        end

        SafeRm.rm_rf!(tmp)
      end)

      :ok
    end

    test "reads no stored secret" do
      _report = SetupState.report()

      refute_received {:secret_writer_get, _key}
    end

    test "publishes the ACL measurement as not measured until Doctor has run" do
      report = SetupState.report()

      assert report["coexistence"]["secret_acl_restricted"] == %{"present" => nil, "keys" => []}
    end
  end

  defp provider_rows(sources) do
    Map.new(SetupState.report(sources)["providers"], &{&1["id"], &1})
  end

  defp sources do
    [
      readiness: fn ->
        %{
          status: :setup_required,
          failures: [
            %{
              component: "provider:anthropic",
              action: "Set ANTHROPIC_API_KEY.",
              gating: true,
              pane: "providers",
              detail_key: "provider:missing_credentials:anthropic"
            }
          ]
        }
      end,
      restart: fn ->
        %{
          required: true,
          reasons: [%{section: "providers", sentence: "Provider settings changed."}]
        }
      end,
      accounts: fn -> %{} end,
      sidecar_installed?: fn -> false end,
      legacy_service_unit: fn -> %{present: true, scope: :user, path: "/tmp/unit.plist"} end,
      secret_acl_restricted: fn -> %{present: false, keys: []} end,
      config_state: fn -> :clear end
    ]
  end

  defp mobile_row(report), do: Enum.find(report["channels"], &(&1["name"] == "mobile"))
  defp imessage_row(report), do: Enum.find(report["channels"], &(&1["name"] == "imessage"))

  defp imessage_failures(report),
    do: Enum.filter(report["readiness"]["failures"], &(&1["component"] == "channel:imessage"))

  defp restore(app, key, nil), do: Application.delete_env(app, key)
  defp restore(app, key, value), do: Application.put_env(app, key, value)
end
