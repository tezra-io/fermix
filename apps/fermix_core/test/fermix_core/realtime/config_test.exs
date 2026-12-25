defmodule FermixCore.Realtime.ConfigTest do
  use ExUnit.Case, async: true

  alias FermixCore.Realtime.Config

  test "defaults to disabled OpenAI realtime config" do
    config = Config.normalize([])

    assert config.enabled? == false
    assert config.provider == "openai"
    assert config.model == "gpt-realtime-2"
    assert config.reasoning_effort == "low"
    assert config.voice == "marin"
    refute Map.has_key?(config, :activation)
    refute Map.has_key?(config, :turn_detection)
    assert config.input_audio_format == "pcm16"
    assert config.output_audio_format == "pcm16"
    assert config.max_chunk_bytes == 16_384
    assert config.max_session_minutes == 15
    refute Map.has_key?(config, :max_estimated_cost_cents_per_session)
    assert config.persist_transcripts? == false
    assert config.persist_audio? == false
    assert config.transcription_model == "whisper-1"
    assert config.max_response_output_tokens == 4_096
  end

  test "persists only the operator-facing realtime config surface" do
    config =
      Config.normalize(
        enabled: true,
        voice: "cedar",
        max_session_minutes: 20,
        persist_transcripts: true
      )

    assert Config.to_keyword(config) == [
             enabled: true,
             provider: "openai",
             engine: "openai_realtime",
             model: "gpt-realtime-2",
             reasoning_effort: "low",
             voice: "cedar",
             max_session_minutes: 20,
             screen_share: true,
             persist_transcripts: true
           ]
  end

  # A call has no money limit any more. The key stays in every config.toml an
  # earlier engine wrote, so it is read past, whatever it holds, and named.
  test "the retired money limit is accepted, dropped and named, for every engine" do
    for engine <- Config.valid_engines(), value <- [35, "35", 0, "none"] do
      table = %{"engine" => engine, "max_estimated_cost_cents_per_session" => value}
      kept = table |> Config.normalize() |> Config.to_keyword()

      assert kept == [engine: engine] |> Config.normalize() |> Config.to_keyword()
      assert [notice] = Config.retired_notices(table)
      assert notice =~ "[fermix_core.realtime] max_estimated_cost_cents_per_session is retired"
    end

    assert Config.retired_keys() == [:max_estimated_cost_cents_per_session]
    assert "max_estimated_cost_cents_per_session" in Config.config_keys()
    assert Config.retired_notices(nil) == []
    assert Config.retired_notices(%{"max_session_minutes" => 20}) == []
  end

  test "accepts custom transcription_model and max_response_output_tokens" do
    config =
      Config.normalize(
        transcription_model: "gpt-4o-transcribe",
        max_response_output_tokens: 2_048
      )

    assert config.transcription_model == "gpt-4o-transcribe"
    assert config.max_response_output_tokens == 2_048
  end

  test "rejects raw audio persistence in V1" do
    assert_raise ArgumentError, ~r/persist_audio/, fn ->
      Config.normalize(persist_audio: true)
    end
  end

  test "rejects unsupported provider" do
    assert_raise ArgumentError, ~r/provider/, fn ->
      Config.normalize(provider: "anthropic")
    end
  end

  test "rejects unsupported realtime model" do
    assert_raise ArgumentError, ~r/model/, fn ->
      Config.normalize(model: "gpt-realtime")
    end
  end

  test "valid_models is the common source, mini first for the dropdown" do
    assert Config.valid_models() == [
             "gpt-realtime-2.1-mini",
             "gpt-realtime-2.1",
             "gpt-realtime-2"
           ]
  end

  test "accepts every model in the common valid list" do
    for model <- Config.valid_models() do
      assert Config.normalize(model: model).model == model
    end
  end

  test "valid_voices lists the full official set, curated voices first for the dropdown" do
    assert Config.valid_voices() == [
             "marin",
             "sage",
             "verse",
             "cedar",
             "alloy",
             "ash",
             "ballad",
             "coral",
             "echo",
             "shimmer"
           ]
  end

  test "accepts an official voice carried over from a pre-dropdown config (upgrade safety)" do
    # Earlier Fermix accepted any voice; validating to only the curated four
    # crashed normalization — which runs on setup render AND daemon boot/readiness
    # — for a config upgraded with e.g. voice: "alloy" or "echo". Every official
    # OpenAI Realtime voice must normalize without raising.
    for voice <- ~w(alloy ash ballad coral echo shimmer) do
      assert Config.normalize(voice: voice).voice == voice
    end
  end

  test "valid_reasoning_efforts is the common source, ordered low to high" do
    assert Config.valid_reasoning_efforts() == ["minimal", "low", "medium", "high", "xhigh"]
  end

  test "accepts every voice and reasoning effort in the common lists" do
    for voice <- Config.valid_voices() do
      assert Config.normalize(voice: voice).voice == voice
    end

    for effort <- Config.valid_reasoning_efforts() do
      assert Config.normalize(reasoning_effort: effort).reasoning_effort == effort
    end
  end

  test "rejects an unsupported voice" do
    assert_raise ArgumentError, ~r/voice/, fn ->
      Config.normalize(voice: "robotic")
    end
  end

  test "rejects an unsupported reasoning effort" do
    # `max` is valid in the main-agent vocabulary but not the Realtime API's.
    assert_raise ArgumentError, ~r/reasoning_effort/, fn ->
      Config.normalize(reasoning_effort: "max")
    end
  end

  test "rejects removed realtime mode settings" do
    for key <- [
          :activation,
          :turn_detection,
          :max_buffer_chunks,
          :idle_timeout_ms,
          :max_input_audio_seconds_per_session,
          :tool_policy,
          :allow_network_tools
        ] do
      assert_raise ArgumentError, ~r/#{key}.*removed/, fn ->
        Config.normalize([{key, "removed"}])
      end
    end
  end

  test "socket_path is rooted under the realtime workspace directory" do
    assert Config.socket_path("/tmp/fermix-home") == "/tmp/fermix-home/realtime.sock"
  end

  describe "engine axis (M41)" do
    test "engine defaults to the Realtime engine so an existing config is untouched" do
      assert Config.normalize([]).engine == "openai_realtime"
      refute Config.live?(Config.normalize([]))
    end

    test "valid_engines names every engine, realtime first" do
      assert Config.valid_engines() == ["openai_realtime", "openai_live", "xai_realtime"]
    end

    test "rejects an unknown engine and names the accepted ones" do
      assert_raise ArgumentError,
                   "realtime.engine must be one of openai_realtime, openai_live, xai_realtime, " <>
                     ~s(got: "gpt_live"),
                   fn -> Config.normalize(engine: "gpt_live") end
    end

    test "valid_models/1 is engine-scoped and valid_models/0 stays the Realtime list" do
      assert Config.valid_models("openai_realtime") == Config.valid_models()
      assert Config.valid_models("openai_live") == ["gpt-live-1.2", "gpt-live-1.1", "gpt-live-1"]
    end

    # The model is the one operator-facing choice, so the combined list and the
    # derivation are two halves of it: every slug the list offers has to resolve
    # to an engine, and the order is the order of the dropdown.
    test "all_models/0 is every catalog, Realtime first, and every slug derives an engine" do
      assert Config.all_models() ==
               Config.valid_models("openai_realtime") ++
                 Config.valid_models("openai_live") ++ Config.valid_models("xai_realtime")

      assert Config.all_models() == ~w(gpt-realtime-2.1-mini gpt-realtime-2.1 gpt-realtime-2
               gpt-live-1.2 gpt-live-1.1 gpt-live-1 grok-voice-3.0)

      for model <- Config.all_models() do
        assert {:ok, engine} = Config.engine_for_model(model)
        assert model in Config.valid_models(engine)
      end
    end

    test "engine_for_model/1 names each engine and answers :error for a slug no engine ships" do
      assert Config.engine_for_model("gpt-realtime-2") == {:ok, "openai_realtime"}
      assert Config.engine_for_model("gpt-realtime-2.1-mini") == {:ok, "openai_realtime"}
      assert Config.engine_for_model("gpt-live-1.2") == {:ok, "openai_live"}
      assert Config.engine_for_model("gpt-live-1.1") == {:ok, "openai_live"}
      assert Config.engine_for_model("gpt-live-1") == {:ok, "openai_live"}
      assert Config.engine_for_model("grok-voice-3.0") == {:ok, "xai_realtime"}
      assert Config.engine_for_model("gpt-realtime-9") == :error
      assert Config.engine_for_model("") == :error
    end

    test "valid_voices/1 is engine-scoped and valid_voices/0 stays the Realtime list" do
      assert Config.valid_voices("openai_realtime") == Config.valid_voices()
      assert length(Config.valid_voices("openai_live")) == 48
      assert "beacon" in Config.valid_voices("openai_live")
      assert "halo" in Config.valid_voices("openai_live")
      refute "beacon" in Config.valid_voices("openai_realtime")
    end

    test "default_model/1 is engine-scoped and keeps the Realtime struct default" do
      assert Config.default_model("openai_realtime") == "gpt-realtime-2"
      assert Config.default_model("openai_live") == "gpt-live-1"
      assert Config.normalize([]).model == Config.default_model("openai_realtime")
    end

    # OpenAI's *Prompting GPT-Live*: GPT-Live 1 hands off by generating its
    # marker; the newer models are told when in plain language.
    test "delegation_wording/1 is the marker for GPT-Live 1 and plain for the newer models" do
      live = fn model -> Config.normalize(engine: "openai_live", model: model) end

      assert Config.delegation_wording(live.("gpt-live-1")) == :spawn_thinking
      assert Config.delegation_wording(live.("gpt-live-1.1")) == :plain
      assert Config.delegation_wording(live.("gpt-live-1.2")) == :plain

      assert_raise FunctionClauseError, fn ->
        Config.delegation_wording(Config.normalize(engine: "xai_realtime"))
      end
    end

    # M117 Stage 3: of the voice models only GPT-Live 1.2 takes pictures.
    test "voice_sees?/1 is true for GPT-Live 1.2 only" do
      assert Config.voice_sees?(Config.normalize(engine: "openai_live", model: "gpt-live-1.2"))
      refute Config.voice_sees?(Config.normalize(engine: "openai_live", model: "gpt-live-1.1"))
      refute Config.voice_sees?(Config.normalize(engine: "openai_live", model: "gpt-live-1"))
      refute Config.voice_sees?(Config.normalize(engine: "xai_realtime"))
      refute Config.voice_sees?(Config.normalize([]))
    end

    test "live?/1 answers for a normalized config" do
      assert Config.live?(Config.normalize(engine: "openai_live"))
      refute Config.live?(Config.normalize(engine: "openai_realtime"))
    end

    test "the live engine takes the live model by default" do
      config = Config.normalize(engine: "openai_live")

      assert config.model == "gpt-live-1"
      assert config.engine == "openai_live"
    end

    # A config written with a newer Live model keeps it through a save and a
    # load: the persist path writes the model back as it was chosen.
    test "the live engine keeps the newer Live models through a round trip" do
      for model <- ~w(gpt-live-1.2 gpt-live-1.1) do
        config = Config.normalize(engine: "openai_live", model: model)

        assert config.model == model
        assert Config.live?(config)
        assert Config.normalize(Config.to_keyword(config)).model == model
      end
    end

    test "the newer Live model under the Realtime engine names the setting to change" do
      assert_raise ArgumentError,
                   ~s(realtime.model gpt-live-1.1 requires engine = "openai_live"; ) <>
                     ~s(set [fermix_core.realtime] engine = "openai_live" or pick a Realtime model),
                   fn -> Config.normalize(engine: "openai_realtime", model: "gpt-live-1.1") end
    end

    test "a Realtime model under the live engine is refused" do
      assert_raise ArgumentError,
                   ~s(realtime.model must be one of gpt-live-1.2, gpt-live-1.1, gpt-live-1 ) <>
                     ~s(when engine = "openai_live", ) <>
                     ~s(got: "gpt-realtime-2.1"),
                   fn -> Config.normalize(engine: "openai_live", model: "gpt-realtime-2.1") end
    end

    test "the live model under the Realtime engine names the setting to change" do
      assert_raise ArgumentError,
                   ~s(realtime.model gpt-live-1 requires engine = "openai_live"; ) <>
                     ~s(set [fermix_core.realtime] engine = "openai_live" or pick a Realtime model),
                   fn -> Config.normalize(model: "gpt-live-1") end
    end

    test "a Realtime-only setting present under the live engine is refused, not ignored" do
      for {key, value} <- [
            reasoning_effort: "low",
            transcription_model: "whisper-1",
            max_response_output_tokens: 2_048
          ] do
        assert_raise ArgumentError,
                     "realtime.#{key} is a Realtime-only setting; remove it from " <>
                       ~s([fermix_core.realtime] or set engine = "openai_realtime"),
                     fn -> Config.normalize([{:engine, "openai_live"}, {key, value}]) end
      end
    end

    test "the live engine normalizes the Realtime-only settings to nil" do
      config = Config.normalize(engine: "openai_live")

      assert config.reasoning_effort == nil
      assert config.transcription_model == nil
      assert config.max_response_output_tokens == nil
    end

    test "the Realtime engine keeps today's defaults for those settings" do
      config = Config.normalize(engine: "openai_realtime")

      assert config.reasoning_effort == "low"
      assert config.transcription_model == "whisper-1"
      assert config.max_response_output_tokens == 4_096
    end

    test "a live-only voice is accepted under live and refused under realtime" do
      assert Config.normalize(engine: "openai_live", voice: "beacon").voice == "beacon"

      assert_raise ArgumentError, ~r/realtime\.voice must be one of/, fn ->
        Config.normalize(voice: "beacon")
      end
    end

    test "every live voice normalizes under the live engine" do
      for voice <- Config.valid_voices("openai_live") do
        assert Config.normalize(engine: "openai_live", voice: voice).voice == voice
      end
    end

    test "to_keyword always emits the engine and drops reasoning_effort under live" do
      keyword = Config.to_keyword(Config.normalize(engine: "openai_live", voice: "cedar"))

      assert Keyword.get(keyword, :engine) == "openai_live"
      assert Keyword.get(keyword, :model) == "gpt-live-1"
      assert Keyword.get(keyword, :voice) == "cedar"
      refute Keyword.has_key?(keyword, :reasoning_effort)
    end

    test "normalize accepts its own to_keyword output for both engines (the save/load loop)" do
      for seed <- [
            [],
            [enabled: true, voice: "cedar", max_session_minutes: 20],
            [engine: "openai_live"],
            [engine: "openai_live", enabled: true, voice: "beacon", persist_transcripts: true],
            [engine: "openai_live", conversation: "private"],
            [engine: "openai_live", conversation: "chat"]
          ] do
        normalized = Config.normalize(seed)

        assert normalized |> Config.to_keyword() |> Config.normalize() == normalized
      end
    end
  end

  # M56 §5: where a Live call's hand-offs run. Absent means the chat's
  # conversation, and the key is written out only once someone sets it, so an
  # unset key and a chosen one stay apart (`persist_transcripts` is written on
  # every save, which is why it could not carry this).
  describe "the conversation setting (M56)" do
    test "absent under Live means the chat, and nothing is written" do
      config = Config.normalize(engine: "openai_live")

      assert config.conversation == nil
      assert Config.conversation(config) == "chat"
      refute Keyword.has_key?(Config.to_keyword(config), :conversation)
    end

    test "a value someone set is kept and written out, the default included" do
      for value <- ~w(chat private) do
        config = Config.normalize(engine: "openai_live", conversation: value)

        assert Config.conversation(config) == value
        assert Keyword.get(Config.to_keyword(config), :conversation) == value
      end
    end

    test "a value outside the two is refused by name" do
      assert_raise ArgumentError,
                   ~s(realtime.conversation must be one of chat, private, got: "shared"),
                   fn -> Config.normalize(engine: "openai_live", conversation: "shared") end
    end

    test "under the Realtime engine it is refused as a Live-only setting, not ignored" do
      assert_raise ArgumentError,
                   "realtime.conversation is a Live-only setting; remove it from " <>
                     ~s([fermix_core.realtime] or set engine = "openai_live"),
                   fn -> Config.normalize(engine: "openai_realtime", conversation: "chat") end

      config = Config.normalize(engine: "openai_realtime")
      assert config.conversation == nil
      refute Keyword.has_key?(Config.to_keyword(config), :conversation)
    end
  end

  # M87 Phase 2: whether a call from the phone may share its camera. Only the
  # task engines take calls from the phone, so it is their setting: on by
  # default, written out on every save as screen sharing is, and refused
  # under the Realtime engine rather than ignored there.
  describe "the camera_share setting (M87)" do
    test "on by default under each task engine, and written out" do
      for engine <- ~w(openai_live xai_realtime) do
        config = Config.normalize(engine: engine)

        assert config.camera_share? == true
        assert Keyword.get(Config.to_keyword(config), :camera_share) == true
      end
    end

    test "turned off, it stays off and is written off" do
      for engine <- ~w(openai_live xai_realtime) do
        config = Config.normalize(engine: engine, camera_share: false)

        assert config.camera_share? == false
        assert Keyword.get(Config.to_keyword(config), :camera_share) == false
      end
    end

    test "under the Realtime engine it is no setting: refused by name, off, never written" do
      assert_raise ArgumentError,
                   "realtime.camera_share is a Live-only setting; remove it from " <>
                     ~s([fermix_core.realtime] or set engine = "openai_live"),
                   fn -> Config.normalize(engine: "openai_realtime", camera_share: true) end

      config = Config.normalize(engine: "openai_realtime")

      assert config.camera_share? == false
      refute Keyword.has_key?(Config.to_keyword(config), :camera_share)
    end

    test "a value that is not a boolean is refused by name" do
      assert_raise ArgumentError,
                   ~s(realtime.camera_share must be a boolean, got: "sometimes"),
                   fn ->
                     Config.normalize(engine: "openai_live", camera_share: "sometimes")
                   end
    end
  end

  # M70: Grok Voice is the third engine, on its own provider. The engine still
  # derives everything else: the provider follows from it, its voices are its
  # own, and every setting it has no use for is refused rather than ignored.
  describe "the Grok engine (M70)" do
    test "takes SpaceXAI's provider, model and default voice, and the Mac's screen" do
      config = Config.normalize(engine: "xai_realtime")

      assert config.provider == "xai"
      assert config.model == "grok-voice-3.0"
      assert config.voice == "eve"
      assert config.screen_share? == true
      assert config.reasoning_effort == nil
      assert config.transcription_model == nil
      assert config.max_response_output_tokens == nil
      assert config.conversation == nil
      assert Config.conversation(config) == "chat"
    end

    test "the engine scopes the model and voice catalogs" do
      assert Config.valid_models("xai_realtime") == ["grok-voice-3.0"]
      assert Config.default_model("xai_realtime") == "grok-voice-3.0"
      assert Config.valid_voices("xai_realtime") == ~w(eve ara rex sal leo)

      for voice <- Config.valid_voices("xai_realtime") do
        assert Config.normalize(engine: "xai_realtime", voice: voice).voice == voice
      end

      assert_raise ArgumentError, ~r/realtime\.voice must be one of eve, ara/, fn ->
        Config.normalize(engine: "xai_realtime", voice: "marin")
      end

      assert_raise ArgumentError, ~r/realtime\.voice must be one of marin/, fn ->
        Config.normalize(voice: "eve")
      end
    end

    test "default_voice/1 is marin for both OpenAI engines and eve for Grok" do
      assert Config.default_voice("openai_realtime") == "marin"
      assert Config.default_voice("openai_live") == "marin"
      assert Config.default_voice("xai_realtime") == "eve"
      assert Config.normalize(engine: "openai_live").voice == "marin"
    end

    test "provider_for_engine/1 names the provider each engine bills" do
      assert Config.provider_for_engine("openai_realtime") == "openai"
      assert Config.provider_for_engine("openai_live") == "openai"
      assert Config.provider_for_engine("xai_realtime") == "xai"
    end

    test "an absent provider is derived, a matching one is kept as a string or an atom" do
      assert Config.normalize(engine: "openai_live").provider == "openai"
      assert Config.normalize(engine: "xai_realtime", provider: "xai").provider == "xai"
      assert Config.normalize(engine: "xai_realtime", provider: :xai).provider == "xai"
      assert Config.normalize(provider: :openai).provider == "openai"
    end

    # A provider that disagrees with the engine is two choices that cannot both
    # hold, so neither wins: the sentence names all three values.
    test "a provider that contradicts the engine is refused naming provider, engine and model" do
      for {seed, provider, engine, model} <- [
            {[engine: "xai_realtime", provider: "openai"], "openai", "xai_realtime",
             "grok-voice-3.0"},
            {[engine: "openai_live", provider: "xai"], "xai", "openai_live", "gpt-live-1"},
            {[provider: "anthropic"], "anthropic", "openai_realtime", "gpt-realtime-2"}
          ] do
        error = assert_raise ArgumentError, fn -> Config.normalize(seed) end

        assert error.message =~ ~s(realtime.provider "#{provider}")
        assert error.message =~ "engine #{engine}"
        assert error.message =~ "model #{model}"
      end
    end

    test "a Realtime model under Grok, and Grok's model under Realtime, name the fix" do
      assert_raise ArgumentError,
                   ~s(realtime.model must be grok-voice-3.0 when engine = "xai_realtime", ) <>
                     ~s(got: "gpt-realtime-2"),
                   fn -> Config.normalize(engine: "xai_realtime", model: "gpt-realtime-2") end

      assert_raise ArgumentError,
                   ~s(realtime.model grok-voice-3.0 requires engine = "xai_realtime"; ) <>
                     ~s(set [fermix_core.realtime] engine = "xai_realtime" or pick a Realtime model),
                   fn -> Config.normalize(model: "grok-voice-3.0") end
    end

    test "a Realtime-only setting under Grok is refused naming the engine" do
      for {key, value} <- [
            reasoning_effort: "low",
            transcription_model: "whisper-1",
            max_response_output_tokens: 2_048
          ] do
        assert_raise ArgumentError,
                     "realtime.#{key} is a Realtime-only setting, not supported by engine " <>
                       "xai_realtime; remove it from [fermix_core.realtime] or set " <>
                       ~s(engine = "openai_realtime"),
                     fn -> Config.normalize([{:engine, "xai_realtime"}, {key, value}]) end
      end
    end

    test "the conversation setting holds under Grok exactly as under Live" do
      for value <- ~w(chat private) do
        config = Config.normalize(engine: "xai_realtime", conversation: value)

        assert Config.conversation(config) == value
        assert Keyword.get(Config.to_keyword(config), :conversation) == value
      end

      assert_raise ArgumentError, ~r/realtime\.conversation must be one of chat, private/, fn ->
        Config.normalize(engine: "xai_realtime", conversation: "shared")
      end
    end

    test "hands_off_tasks?/1 is true for both task engines and live?/1 stays Live's" do
      assert Config.hands_off_tasks?(Config.normalize(engine: "openai_live"))
      assert Config.hands_off_tasks?(Config.normalize(engine: "xai_realtime"))
      refute Config.hands_off_tasks?(Config.normalize(engine: "openai_realtime"))

      refute Config.live?(Config.normalize(engine: "xai_realtime"))
    end

    # M117: the voice still sees nothing (M70 §07), but a call shows the Mac's
    # screen to the agent at a hand-off, as GPT Live's does, so screen_share
    # is Grok's setting too, on by default.
    test "screen_share is taken under Grok as under GPT Live" do
      for engine <- ~w(xai_realtime openai_live) do
        assert Config.normalize(engine: engine).screen_share? == true
        assert Config.normalize(engine: engine, screen_share: true).screen_share? == true
        assert Config.normalize(engine: engine, screen_share: false).screen_share? == false
      end
    end

    test "to_keyword writes the provider, no Realtime-only keys and screen sharing" do
      config = Config.normalize(engine: "xai_realtime", enabled: true, voice: "rex")

      assert Config.to_keyword(config) == [
               enabled: true,
               provider: "xai",
               engine: "xai_realtime",
               model: "grok-voice-3.0",
               voice: "rex",
               max_session_minutes: 15,
               screen_share: true,
               persist_transcripts: false,
               camera_share: true
             ]
    end

    # AGENTS "Config round-trips": the persist path writes `to_keyword/1`, and
    # the app environment holds what an earlier normalize left there, strings
    # from the settings file or atoms from a hand-set environment.
    test "normalize accepts its own to_keyword output for every engine and app-env shape" do
      for seed <- [
            [engine: "xai_realtime"],
            [engine: "xai_realtime", provider: "xai", voice: "sal", conversation: "private"],
            [engine: :xai_realtime, provider: :xai, voice: :leo, conversation: :chat],
            [engine: "xai_realtime", screen_share: false, persist_transcripts: true],
            [engine: :xai_realtime, screen_share: "true"],
            [engine: "xai_realtime", camera_share: false],
            [engine: :openai_live, camera_share: "false", conversation: "private"],
            %{"engine" => "xai_realtime", "provider" => "xai", "voice" => "ara"},
            [engine: :openai_live, provider: :openai, voice: :beacon],
            [engine: :openai_realtime, provider: :openai, reasoning_effort: :high],
            [{"engine", "openai_live"}, {"conversation", "chat"}]
          ] do
        normalized = Config.normalize(seed)

        assert normalized |> Config.to_keyword() |> Config.normalize() == normalized
      end
    end
  end
end
