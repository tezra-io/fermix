defmodule FermixCore.PhoneCalls.ConfigTest do
  # `normalize/1`, `validate/1` and `to_keyword/1` take explicit input. The
  # tests of `get/0` and the key resolvers set the application environment they
  # read and restore it, so the module runs alone.
  use ExUnit.Case, async: false

  alias FermixCore.PhoneCalls.CarrierProfile
  alias FermixCore.PhoneCalls.Config
  alias FermixCore.PhoneCalls.Readiness
  alias FermixCore.Realtime.Config, as: RealtimeConfig

  # Invented values, in the 555-01XX range NANPA reserves for fiction.
  @caller "+14155550142"

  describe "normalize/1" do
    test "an absent or empty section is the disabled default with the Live default voice" do
      for raw <- [nil, [], %{}] do
        assert %Config{
                 enabled: false,
                 voice: voice,
                 caller_number: nil,
                 sip_username: nil,
                 sip_password: nil
               } = Config.normalize(raw)

        assert voice == RealtimeConfig.default_voice(CarrierProfile.default().voice_engine)
      end
    end

    test "reads TOML string keys, atom keys and a keyword" do
      expected = %Config{
        enabled: true,
        voice: "cedar",
        caller_number: @caller,
        sip_username: "fermixtrunk01",
        sip_password: nil
      }

      toml = %{
        "enabled" => true,
        "voice" => "cedar",
        "caller_number" => @caller,
        "sip_username" => "fermixtrunk01"
      }

      assert Config.normalize(toml) == expected

      assert Config.normalize(%{
               enabled: true,
               voice: "cedar",
               caller_number: @caller,
               sip_username: "fermixtrunk01"
             }) == expected

      assert Config.normalize(
               enabled: true,
               voice: "cedar",
               caller_number: @caller,
               sip_username: "fermixtrunk01"
             ) == expected
    end

    test "a blank optional value is unset, so a cleared field clears" do
      assert %Config{caller_number: nil, sip_username: nil, sip_password: nil} =
               Config.normalize(caller_number: "  ", sip_username: "", sip_password: "")
    end

    test "every GPT-Live voice the engine ships is accepted, and nothing else" do
      for voice <- RealtimeConfig.valid_voices(CarrierProfile.default().voice_engine) do
        assert Config.normalize(voice: voice).voice == voice
      end

      refute "eve" in RealtimeConfig.valid_voices(CarrierProfile.default().voice_engine)
      assert {:error, [{:voice, :unknown_voice}]} = Config.validate(voice: "eve")
    end

    test "an engine is GPT-Live's unless the section names Grok's, and nothing else" do
      assert Config.normalize(nil).engine == "openai_live"
      assert Config.normalize(engine: "openai_live").engine == "openai_live"
      assert Config.normalize(%{"engine" => "xai_realtime"}).engine == "xai_realtime"

      for engine <- ["openai_realtime", "grok", "", " xai_realtime"] do
        assert Config.validate(engine: engine) == {:error, [{:engine, :unknown_engine}]},
               inspect(engine)
      end

      assert Config.validate(engine: :xai_realtime) == {:error, [{:engine, :not_a_string}]}

      error = assert_raise ArgumentError, fn -> Config.normalize(engine: "openai_realtime") end
      assert error.message =~ "engine must be one of openai_live, xai_realtime"
    end

    # The voice is the chosen engine's: Grok's catalog shares no voice with
    # GPT-Live's, and an unset voice is the engine's own default.
    test "the voice is the chosen engine's, its default when unset" do
      grok_voices = RealtimeConfig.valid_voices("xai_realtime")

      assert Config.normalize(engine: "xai_realtime").voice == "eve"

      for voice <- grok_voices,
          do: assert(Config.normalize(engine: "xai_realtime", voice: voice).voice == voice)

      assert Config.validate(engine: "xai_realtime", voice: "marin") ==
               {:error, [{:voice, :unknown_voice}]}

      assert Config.validate(voice: "rex") == {:error, [{:voice, :unknown_voice}]}

      error =
        assert_raise ArgumentError, fn ->
          Config.normalize(engine: "xai_realtime", voice: "cedar")
        end

      assert error.message =~ "voice must be one of #{Enum.join(grok_voices, ", ")}"
    end

    # Under an engine the section refuses, the voice cannot be judged against
    # a catalog: only that engine is the problem.
    test "an unknown engine is the one problem, whatever voice beside it" do
      assert Config.validate(engine: "bogus", voice: "eve") ==
               {:error, [{:engine, :unknown_engine}]}

      assert {:error, problems} = Config.validate(engine: "bogus", voice: 7)
      assert Enum.sort(problems) == [{:engine, :unknown_engine}, {:voice, :not_a_string}]
    end

    test "raises naming the section, each key and its reason" do
      error =
        assert_raise ArgumentError, fn ->
          Config.normalize(%{"enabled" => "yes", "voice" => "eve", "trunk" => "sip.example"})
        end

      assert error.message =~ "[fermix_core.phone_calls]"
      assert error.message =~ "enabled"
      assert error.message =~ "voice"
      assert error.message =~ "trunk"
    end

    test "is idempotent over its own inverse" do
      config =
        Config.normalize(
          enabled: true,
          voice: "cedar",
          caller_number: @caller,
          sip_username: "fermixtrunk01",
          sip_password: "@keyring"
        )

      assert config |> Config.to_keyword() |> Config.normalize() == config
    end
  end

  describe "validate/1 reports every problem, each with its own reason" do
    test "type and value classes" do
      assert {:error, problems} =
               Config.validate(%{
                 "enabled" => 1,
                 "voice" => 7,
                 "caller_number" => "4155550142",
                 "sip_username" => "trunk\nuser",
                 "sip_password" => String.duplicate("p", 4097),
                 "provider_url" => "sips:sip.example.com"
               })

      assert {:enabled, :not_boolean} in problems
      assert {:voice, :not_a_string} in problems
      assert {:caller_number, :not_e164} in problems
      assert {:sip_username, :control_characters} in problems
      assert {:sip_password, :too_long} in problems
      assert {"provider_url", :unknown_key} in problems
      assert length(problems) == 6
    end

    test "a caller number outside the US states and DC, or a special number, is refused" do
      assert Config.validate(caller_number: "+14165550142") ==
               {:error, [{:caller_number, :destination_not_us}]}

      assert Config.validate(caller_number: "+18005550142") ==
               {:error, [{:caller_number, :emergency_or_special_number}]}

      assert Config.validate(caller_number: "+11125550142") ==
               {:error, [{:caller_number, :not_nanp_number}]}
    end

    test "the trunk username follows the provider's digest bounds" do
      assert {:error, [{:sip_username, :too_long}]} =
               Config.validate(sip_username: String.duplicate("u", 257))

      assert {:ok, %Config{}} = Config.validate(sip_username: String.duplicate("u", 256))

      assert {:error, [{:sip_password, :control_characters}]} =
               Config.validate(sip_password: "pass\u0000word")
    end

    test "a valid section" do
      assert {:ok, %Config{enabled: true, caller_number: @caller}} =
               Config.validate(enabled: true, caller_number: @caller)
    end
  end

  describe "to_keyword/1" do
    test "writes only what is set, so the default section renders nothing" do
      assert Config.to_keyword(Config.normalize(nil)) == []
    end

    test "writes every set key in a fixed order" do
      config = %Config{
        enabled: true,
        voice: "cedar",
        caller_number: @caller,
        sip_username: "fermixtrunk01",
        sip_password: "@keyring"
      }

      assert Config.to_keyword(config) == [
               enabled: true,
               voice: "cedar",
               caller_number: @caller,
               sip_username: "fermixtrunk01",
               sip_password: "@keyring"
             ]
    end

    test "the default voice is not pinned into the file" do
      default = RealtimeConfig.default_voice(CarrierProfile.default().voice_engine)
      assert Config.to_keyword(struct!(Config.normalize(nil), voice: default)) == []
    end

    # The default engine is not written, so a home that never chose one keeps
    # calling with GPT-Live after any release changes what it renders.
    test "writes the engine only when it is not the default, the voice only when not its default" do
      assert Config.to_keyword(Config.normalize(engine: "openai_live", voice: "marin")) == []

      assert Config.to_keyword(Config.normalize(engine: "xai_realtime")) == [
               engine: "xai_realtime"
             ]

      assert Config.to_keyword(Config.normalize(engine: "xai_realtime", voice: "rex")) ==
               [engine: "xai_realtime", voice: "rex"]
    end

    # The "Config round-trips" rule, for both engines: the inverse of every
    # normalized shape normalizes back to it.
    test "is normalize/1's exact inverse on either engine" do
      for config <- [
            %Config{},
            %Config{enabled: true, voice: "cedar", caller_number: @caller},
            %Config{engine: "xai_realtime", voice: "eve"},
            %Config{
              enabled: true,
              engine: "xai_realtime",
              voice: "rex",
              caller_number: @caller,
              sip_username: "fermixtrunk01",
              sip_password: "@keyring"
            }
          ] do
        assert config |> Config.to_keyword() |> Config.normalize() == config, inspect(config)
      end
    end
  end

  test "the password never appears when a config is inspected" do
    config = Config.normalize(sip_password: "invented-trunk-password")
    refute inspect(config) =~ "invented-trunk-password"
  end

  test "config_keys/0 is exactly the section's settable surface" do
    assert Config.config_keys() == [
             :enabled,
             :engine,
             :voice,
             :caller_number,
             :sip_username,
             :sip_password
           ]
  end

  describe "reading the running settings" do
    setup do
      phone_calls = Application.fetch_env(:fermix_core, :phone_calls)
      providers = Application.fetch_env(:fermix_core, :providers)

      on_exit(fn ->
        restore(:phone_calls, phone_calls)
        restore(:providers, providers)
      end)

      :ok
    end

    test "get/0 and enabled?/0 read the section from application environment" do
      Application.put_env(:fermix_core, :phone_calls, [])
      refute Config.enabled?()

      Application.put_env(:fermix_core, :phone_calls, enabled: true, caller_number: @caller)
      assert %Config{enabled: true, caller_number: @caller} = Config.get()
      assert Config.enabled?()
    end

    test "sip_password/1 is the stored password, never a sentinel or a blank" do
      assert Config.sip_password(struct!(Config.normalize(nil), sip_password: "invented-pw")) ==
               {:ok, "invented-pw"}

      for unresolved <- [nil, "@keyring", "@file"] do
        assert Config.sip_password(struct!(Config.normalize(nil), sip_password: unresolved)) ==
                 {:error, :sip_password_missing}
      end
    end

    test "openai_api_key/0 reads the OpenAI provider's key, never SpaceXAI's" do
      Application.put_env(:fermix_core, :providers, xai: [api_key: "xai-invented"])
      assert Config.openai_api_key() == {:error, :openai_api_key_missing}

      Application.put_env(:fermix_core, :providers,
        openai: [api_key: "@keyring"],
        xai: [api_key: "xai-invented"]
      )

      assert Config.openai_api_key() == {:error, :openai_api_key_missing}

      Application.put_env(:fermix_core, :providers, openai: [api_key: "sk-invented"])
      assert Config.openai_api_key() == {:ok, "sk-invented"}
    end

    test "xai_api_key/0 reads the SpaceXAI provider's key, never OpenAI's" do
      Application.put_env(:fermix_core, :providers, openai: [api_key: "sk-invented"])
      assert Config.xai_api_key() == {:error, :xai_api_key_missing}

      Application.put_env(:fermix_core, :providers,
        xai: [api_key: "@keyring"],
        openai: [api_key: "sk-invented"]
      )

      assert Config.xai_api_key() == {:error, :xai_api_key_missing}

      Application.put_env(:fermix_core, :providers, xai: [api_key: "xai-invented"])
      assert Config.xai_api_key() == {:ok, "xai-invented"}
    end

    # The Grok profile authenticates with the SpaceXAI key, the trunk's
    # credentials the same.
    test "credentials/2 for a profile that authenticates with SpaceXAI resolves its key" do
      set = struct!(Config.normalize(nil), sip_username: "fermixtrunk01", sip_password: "pw-1")
      grok = Config.profile(%{set | engine: "xai_realtime", voice: "eve"})

      Application.put_env(:fermix_core, :providers,
        openai: [api_key: "sk-invented"],
        xai: [api_key: "xai-invented"]
      )

      assert Config.credentials(set, grok) ==
               {:ok,
                %{api_key: "xai-invented", sip_username: "fermixtrunk01", sip_password: "pw-1"}}

      Application.put_env(:fermix_core, :providers, openai: [api_key: "sk-invented"])
      assert Config.credentials(set, grok) == {:error, :xai_api_key_missing}
      assert Config.api_key(grok) == {:error, :xai_api_key_missing}
      assert Config.api_key(Config.profile(set)) == {:ok, "sk-invented"}
    end

    # One vocabulary for what is missing: a credential read answers in the
    # words `Readiness` names each requirement with.
    test "credentials/2 resolves all three, or names the first missing in Readiness's words" do
      Application.put_env(:fermix_core, :providers, openai: [api_key: "sk-invented"])
      set = struct!(Config.normalize(nil), sip_username: "fermixtrunk01", sip_password: "pw-1")
      profile = Config.profile(set)

      assert Config.credentials(set, profile) ==
               {:ok,
                %{api_key: "sk-invented", sip_username: "fermixtrunk01", sip_password: "pw-1"}}

      assert Config.credentials(%{set | sip_username: nil}, profile) ==
               {:error, :sip_username_missing}

      assert Config.credentials(%{set | sip_password: "@keyring"}, profile) ==
               {:error, :sip_password_missing}

      Application.put_env(:fermix_core, :providers, [])
      assert Config.credentials(set, profile) == {:error, :openai_api_key_missing}

      for word <- [
            :openai_api_key_missing,
            :xai_api_key_missing,
            :sip_username_missing,
            :sip_password_missing
          ] do
        assert word in Readiness.reasons()
      end
    end
  end

  describe "profile/1" do
    test "a section that names no engine runs on the default profile, GPT-Live's" do
      for config <- [Config.normalize(nil), Config.normalize(enabled: true, voice: "cedar")] do
        assert Config.profile(config) == CarrierProfile.default()
        assert Config.profile(config).id == "telnyx_credential_v1"
      end
    end

    test "the model, the profile and the trunk are no settings of the section" do
      for key <- [:model, :carrier_profile, :trunk_address, :provider_url, :transport],
          do: refute(key in Config.config_keys())
    end

    test "the section's engine chooses the certified profile of that engine" do
      grok = Config.normalize(engine: "xai_realtime")
      assert Config.profile(grok) == CarrierProfile.fetch!("telnyx_credential_grok_v1")
      assert Config.profile(Config.normalize(engine: "openai_live")) == CarrierProfile.default()
    end

    test "a section built by hand with an engine no profile certifies is a defect, said loudly" do
      assert_raise ArgumentError, ~r/"openai_realtime"/, fn ->
        Config.profile(%Config{engine: "openai_realtime"})
      end
    end

    test "the voices and the default voice are the profile's engine's catalog" do
      profile = CarrierProfile.default()
      assert Config.voices(profile) == RealtimeConfig.valid_voices(profile.voice_engine)
      assert Config.default_voice(profile) == RealtimeConfig.default_voice(profile.voice_engine)
      assert Config.normalize(nil).voice == Config.default_voice(profile)
    end
  end

  defp restore(key, {:ok, value}), do: Application.put_env(:fermix_core, key, value)
  defp restore(key, :error), do: Application.delete_env(:fermix_core, key)
end
