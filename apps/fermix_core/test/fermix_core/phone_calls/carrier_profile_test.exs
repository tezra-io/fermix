defmodule FermixCore.PhoneCalls.CarrierProfileTest do
  # Pure: the certified profiles are constants of the engine.
  use ExUnit.Case, async: true

  alias FermixCore.PhoneCalls.CallTransport
  alias FermixCore.PhoneCalls.CarrierProfile
  alias FermixCore.PhoneCalls.Config
  alias FermixCore.PhoneCalls.Grok
  alias FermixCore.PhoneCalls.OpenAILive
  alias FermixCore.PhoneCalls.Prompt
  alias FermixCore.Realtime.Config, as: RealtimeConfig

  describe "the registry" do
    test "two profiles are certified, GPT-Live's first: the owner's Telnyx connection, each engine" do
      assert [%CarrierProfile{} = profile, %CarrierProfile{} = grok] = CarrierProfile.all()

      assert profile == %CarrierProfile{
               id: "telnyx_credential_v1",
               voice_engine: "openai_live",
               model: "gpt-live-1",
               transport: OpenAILive.Transport,
               engine_name: "GPT-Live",
               vendor_name: "OpenAI",
               api_key_provider: :openai,
               prompt_policy: "gpt-live.1",
               telephone: :vendor,
               provider_ringing_limit_ms: 3 * 60 * 1000,
               provider_connected_limit_ms: 2 * 60 * 60 * 1000
             }

      # The carrier's own limits, both placeholders until a real call measures them.
      assert grok == %CarrierProfile{
               id: "telnyx_credential_grok_v1",
               voice_engine: "xai_realtime",
               model: "grok-voice-3.0",
               transport: Grok.Transport,
               engine_name: "Grok",
               vendor_name: "SpaceXAI",
               api_key_provider: :xai,
               prompt_policy: "grok.1",
               telephone: :fermix,
               provider_ringing_limit_ms: 3 * 60 * 1000,
               provider_connected_limit_ms: 10 * 60 * 1000
             }
    end

    test "the section's engine chooses its profile, GPT-Live's when it names none" do
      assert Config.profile(%Config{}).id == "telnyx_credential_v1"
      assert Config.profile(%Config{enabled: true}) == CarrierProfile.default()

      assert Config.profile(%Config{engine: "xai_realtime", voice: "eve"}).id ==
               "telnyx_credential_grok_v1"
    end

    test "for_engine/1 finds the one profile of each engine, and knows no other" do
      assert CarrierProfile.engines() == ["openai_live", "xai_realtime"]

      for profile <- CarrierProfile.all(),
          do: assert(CarrierProfile.for_engine(profile.voice_engine) == {:ok, profile})

      for unknown <- ["openai_realtime", "", nil, :openai_live],
          do: assert(CarrierProfile.for_engine(unknown) == :error)
    end

    test "the ids are unique, and each prompt policy renders" do
      ids = Enum.map(CarrierProfile.all(), & &1.id)
      assert ids == Enum.uniq(ids)

      for profile <- CarrierProfile.all() do
        assert Prompt.version(profile) =~ profile.prompt_policy
      end
    end

    test "the default is the one a section that names none runs on" do
      assert CarrierProfile.default() == hd(CarrierProfile.all())
    end

    test "fetch/1 finds a profile by the id a row records, and knows no other" do
      assert {:ok, %CarrierProfile{id: "telnyx_credential_v1"}} =
               CarrierProfile.fetch("telnyx_credential_v1")

      for unknown <- ["telnyx_credential_v0", "", nil, :telnyx_credential_v1],
          do: assert(CarrierProfile.fetch(unknown) == :error)
    end

    test "fetch!/1 raises for an id this engine does not know, naming it" do
      assert %CarrierProfile{id: "telnyx_credential_v1"} =
               CarrierProfile.fetch!("telnyx_credential_v1")

      assert_raise ArgumentError, ~r/"telnyx_invented_v9"/, fn ->
        CarrierProfile.fetch!("telnyx_invented_v9")
      end
    end

    test "every profile names a model its engine ships and a transport of the seam" do
      callbacks =
        CallTransport.behaviour_info(:callbacks) --
          CallTransport.behaviour_info(:optional_callbacks)

      for profile <- CarrierProfile.all() do
        assert profile.model in RealtimeConfig.valid_models(profile.voice_engine)
        assert Code.ensure_loaded?(profile.transport)

        for {name, arity} <- callbacks,
            do: assert(function_exported?(profile.transport, name, arity), "#{name}/#{arity}")
      end
    end
  end

  describe "signalling_address/0" do
    # Telnyx signs TLS for this host on this port; GPT-Live names it as its
    # create's trunk (`OpenAILive.TransportTest`).
    test "the certified carrier takes a call request at Telnyx's SIP signalling, over TLS" do
      assert CarrierProfile.signalling_address() == %{host: "sip.telnyx.com", port: 5061}
    end
  end

  describe "check_credential/2, the connection's one rule" do
    test "a username of 1 to 256 bytes and a password of 1 to 4096" do
      assert CarrierProfile.check_credential(:username, String.duplicate("u", 256)) == :ok
      assert CarrierProfile.check_credential(:password, String.duplicate("p", 4_096)) == :ok

      assert CarrierProfile.check_credential(:username, String.duplicate("u", 257)) ==
               {:error, :too_long}

      assert CarrierProfile.check_credential(:password, String.duplicate("p", 4_097)) ==
               {:error, :too_long}
    end

    test "never empty, never a line break or NUL, always a string" do
      for kind <- [:username, :password] do
        assert CarrierProfile.check_credential(kind, "") == {:error, :empty}
        assert CarrierProfile.check_credential(kind, nil) == {:error, :not_a_string}

        for bad <- ["pw\r1", "pw\n1", "pw" <> <<0>> <> "1"],
            do:
              assert(CarrierProfile.check_credential(kind, bad) == {:error, :control_characters})
      end
    end
  end
end
