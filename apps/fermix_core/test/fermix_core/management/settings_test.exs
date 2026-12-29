defmodule FermixCore.Management.SettingsTest do
  @moduledoc """
  The settings descriptor and its writes (M34 native setup §7.3, §7.7).

  Every case establishes its own home and its own application environment in
  `setup` and restores both in `on_exit`: rows are a projection of global
  configuration, so a case reading what an earlier module left behind would pass
  or fail on test order.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.Browser.Error, as: BrowserError
  alias FermixCore.Management.Copy
  alias FermixCore.Management.Router
  alias FermixCore.Management.Secrets
  alias FermixCore.Management.Settings
  alias FermixCore.Management.Settings.AnswerMap
  alias FermixCore.Management.Settings.Browser
  alias FermixCore.Management.Settings.Row
  alias FermixCore.Management.Settings.Voice
  alias FermixCore.Providers.Descriptor
  alias FermixCore.Providers.ModelCatalog
  alias FermixCore.Readiness
  alias FermixCore.Realtime.Config, as: RealtimeConfig
  alias FermixCore.Sandbox.Config, as: SandboxConfig
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Setup.RestartState
  alias FermixCore.Setup.SecretWriter
  alias FermixCore.Transcription
  alias FermixCore.Transcription.Local, as: LocalTranscription
  alias FermixCore.Transcription.Local.SidecarInstaller, as: SttInstaller
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.SecretWriterStub

  @core_keys [
    :providers,
    :routing,
    :personalization,
    :agent,
    :compaction,
    :memory,
    :skill_curation,
    :open_loops,
    :trace_retention,
    :realtime,
    :transcription,
    :meetings,
    :computer_use,
    :computer_history,
    :computer,
    :harness,
    :tools,
    :sandbox,
    :browser,
    :secret_writer,
    :secret_store
  ]
  @channel_keys [
    :telegram,
    :whatsapp,
    :discord,
    :slack,
    :signal,
    :acp,
    :mobile,
    :imessage,
    :accessories
  ]

  @row_fields ~w(
    key kind label footer info example advanced value present options min max step restart
    read_only suggestions unit format
  )

  setup {FermixTestSupport.AppSettings, :restore_on_exit}

  setup do
    home = System.get_env("FERMIX_HOME")
    core = Map.new(@core_keys, fn key -> {key, Application.get_env(:fermix_core, key)} end)

    channels =
      Map.new(@channel_keys, fn key -> {key, Application.get_env(:fermix_channels, key)} end)

    Application.put_env(:fermix_core, :secret_writer, SecretWriterStub)
    SecretWriterStub.reset()

    tmp = SafeRm.make_tmp_dir!("management_settings_home")
    System.put_env("FERMIX_HOME", tmp)
    # The tree already runs one restart state, and it is the one every writer
    # consults. Recording the baseline against this home is what makes each case
    # start from a known `config_state` instead of a cached answer about the
    # home the previous case used.
    :ok = RestartState.record_persisted_baseline()

    on_exit(fn ->
      Enum.each(core, fn {key, value} -> restore(:fermix_core, key, value) end)
      Enum.each(channels, fn {key, value} -> restore(:fermix_channels, key, value) end)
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

  describe "the section inventory" do
    test "publishes one section per provider descriptor, under the providers pane" do
      ids = Enum.map(Settings.sections(), & &1.id)

      for descriptor <- Descriptor.all() do
        assert "providers.#{descriptor.id}" in ids
      end
    end

    # On a Mac, every channel readiness knows has a section. iMessage is the
    # one that exists only there, so the host is named rather than inherited.
    test "publishes one section per channel plus the editors surface" do
      sections = Settings.sections(macos?: true)

      for channel <- Readiness.channels() do
        assert Enum.any?(sections, &(&1.id == "channels.#{channel}"))
      end

      assert Enum.any?(sections, &(&1.id == "editors" and &1.pane == "channels"))
    end

    # The inventory is the one enumerator: a section reachable through `get/2`
    # and absent from it would be a fourth hand-written list for a client to
    # discover by accident.
    test "every published section can be read, and every id is unique" do
      ids = Enum.map(Settings.sections(), & &1.id)

      assert ids == Enum.uniq(ids)

      for %{id: id} <- Settings.sections() do
        assert {:ok, %{"id" => ^id}} = Settings.get(id)
      end
    end

    test "every pane a section names is a pane the app routes to" do
      # `always_on` is the Always On pane the apps add with M75 (§14), and
      # `phone_calls` Phone calls' own pane beside Meetings (M94).
      panes = ~w(providers personality memory channels cues voice phone_calls meetings computer
                 coding search images sandbox browser secrets always_on)

      for section <- Settings.sections() do
        assert section.pane in panes, "#{section.id} names an unroutable pane"
      end
    end

    test "titles are sentence case and carry no wire punctuation" do
      for %{id: id, title: title} <- Settings.sections() do
        assert title != "", "#{id} has no title"
        refute title =~ "—", "#{id} title carries an em dash"
        refute title =~ "!", "#{id} title carries an exclamation mark"
      end
    end
  end

  # `info` is free text a call site hands in rather than a value this module
  # derives, so the builder refuses what no surface can draw: an empty string is
  # an info control with nothing behind it, and anything else is not the shape
  # the wire publishes.
  describe "the row builder" do
    test "a row carries no explanation unless its call site declares one" do
      assert Row.new("k", :text, "Label", restart: false)["info"] == nil
    end

    test "a declared explanation is published verbatim" do
      row = Row.new("k", :text, "Label", restart: false, info: "The longer story.")

      assert row["info"] == "The longer story."
    end

    test "an empty or non-string explanation fails at build time" do
      assert_raise ArgumentError, ~r/row k declared/, fn ->
        Row.new("k", :text, "Label", restart: false, info: "")
      end

      assert_raise ArgumentError, ~r/row k declared/, fn ->
        Row.new("k", :text, "Label", restart: false, info: :venice)
      end
    end

    test "a row is not advanced unless its call site says so" do
      assert Row.new("k", :text, "Label", restart: false)["advanced"] == false
      assert Row.new("k", :text, "Label", restart: false, advanced: true)["advanced"] == true
    end

    test "a non-boolean advanced flag fails at build time" do
      assert_raise ArgumentError, ~r/row k declared a non-boolean advanced/, fn ->
        Row.new("k", :text, "Label", restart: false, advanced: "yes")
      end
    end

    # A choice greyed out with no reason is one the operator cannot act on.
    test "a disabled option must say why" do
      assert Row.option("v", "Label", disabled: true, hint: "Not here.")["hint"] == "Not here."

      for hint <- [nil, ""] do
        assert_raise ArgumentError, ~r/option v is disabled without a hint/, fn ->
          Row.option("v", "Label", disabled: true, hint: hint)
        end
      end
    end
  end

  describe "one section's rows" do
    test "an unknown section is refused rather than answered empty" do
      assert Settings.get("nonesuch") == {:error, {:unknown_section, "nonesuch"}}
    end

    # The client decodes a fixed record. A field the daemon omits is a decode
    # failure, not a default.
    test "every row of every section carries every published field" do
      for %{id: id} <- Settings.sections(), row <- rows(id) do
        assert Enum.sort(Map.keys(row)) == Enum.sort(@row_fields),
               "#{id}/#{row["key"]} does not carry the published row shape"

        assert row["kind"] in Enum.map(Row.kinds(), &Atom.to_string/1)
        assert is_boolean(row["restart"]) and is_boolean(row["read_only"])
      end
    end

    test "a secret row reports presence and never a value" do
      for %{id: id} <- Settings.sections(), row <- rows(id), row["kind"] == "secret" do
        assert row["value"] == nil, "#{id}/#{row["key"]} carries a secret value"
        assert is_boolean(row["present"]), "#{id}/#{row["key"]} does not report presence"
      end
    end

    # The key behind this row is the NAMES of the environment variables a
    # sandboxed command may read. A label that says "variable" alone reads as a
    # setting of the sandbox rather than as the process environment, and the
    # footer is the only place the names-not-values distinction is made.
    test "the sandbox allow row names environment variables and says values are hidden" do
      row = row("sandbox", "sandbox_env_allow")

      assert row["label"] == "Allowed environment variables"
      assert row["footer"] == "These are names only. Values are never shown here."
    end

    test "only a number row carries a unit or a format" do
      for %{id: id} <- Settings.sections(), row <- rows(id), row["kind"] != "number" do
        assert row["unit"] == nil, "#{id}/#{row["key"]} carries a unit"
        assert row["format"] == nil, "#{id}/#{row["key"]} carries a number format"
      end
    end

    test "a choice row publishes options and no other kind does" do
      for %{id: id} <- Settings.sections(), row <- rows(id), row["kind"] != "choice" do
        assert row["options"] == [], "#{id}/#{row["key"]} publishes options"
      end
    end

    # The restart flag is derived from the same list that decides what
    # `restart.required` reports, so a row can never deny a restart the very
    # next `overview.get` asks for.
    test "a row is flagged exactly when its own section is boot-bound" do
      assert Enum.all?(rows("channels.telegram"), & &1["restart"])
      assert Enum.all?(rows("realtime"), & &1["restart"])
      assert %{"restart" => true} = row("sandbox", "sandbox_mode")
      assert %{"restart" => true} = row("sandbox", "sandbox_profile")
      # The environment policy is read on every command (M45 §4.5).
      assert %{"restart" => false} = row("sandbox", "sandbox_env_allow")

      refute Enum.any?(rows("memory"), & &1["restart"])
      refute Enum.any?(rows("transcription"), & &1["restart"])
      assert %{"restart" => false} = row("personalization", "user_name")
      assert %{"restart" => true} = row("personalization", "skill_curation_enabled")
      assert %{"restart" => true} = row("personalization", "open_loops_enabled")
    end

    # M106 §8: the footer names where suggestions arrive: the Fermix app as a
    # place, never its internal word; a DM by its platform's word as before.
    test "the skill-curation footer names the Fermix app as a place, a DM as it always did" do
      jobs = Application.fetch_env(:fermix_core, :jobs)
      telegram = Application.fetch_env(:fermix_channels, :telegram)

      on_exit(fn ->
        restore_fetched(:fermix_core, :jobs, jobs)
        restore_fetched(:fermix_channels, :telegram, telegram)
      end)

      Application.delete_env(:fermix_channels, :telegram)

      Application.put_env(:fermix_core, :jobs,
        delivery_channels: FermixTestSupport.AppInbox.channels()
      )

      assert %{"footer" => "Suggestions arrive in the Fermix app."} =
               row("personalization", "skill_curation_enabled")

      Application.put_env(:fermix_core, :jobs, delivery_channels: %{})
      Application.put_env(:fermix_channels, :telegram, owner_user_id: "40017")

      assert %{"footer" => "Suggestions arrive in telegram."} =
               row("personalization", "skill_curation_enabled")
    end

    test "every channel section carries its credentials and a real enable toggle" do
      for channel <- Readiness.channels() do
        rows = rows("channels.#{channel}")
        keys = Enum.map(rows, & &1["key"])

        assert "#{channel}_enabled" in keys, "#{channel} has no enable toggle"
        assert "#{channel}_owner_user_id" in keys, "#{channel} has no owner id"
      end

      whatsapp = Enum.map(rows("channels.whatsapp"), & &1["key"])

      for key <- ~w(whatsapp_access_token whatsapp_verify_token whatsapp_app_secret) do
        assert key in whatsapp, "WhatsApp cannot be completed without #{key}"
      end
    end

    test "the telegram toggle shows the shipped default before anything is configured" do
      Application.put_env(:fermix_channels, :telegram, [])
      Application.put_env(:fermix_channels, :discord, [])

      assert %{"value" => true} = row("channels.telegram", "telegram_enabled")
      assert %{"value" => false} = row("channels.discord", "discord_enabled")
    end

    test "meeting help distinguishes Google Meet setup from Zoom credentials" do
      assert row("meetings", "meetings_enabled")["footer"] ==
               "Google Meet needs the notetaker and a browser, Zoom the IDs below."
    end

    test "a provider section reads its own block" do
      Application.put_env(:fermix_core, :providers,
        anthropic: [default_model: "claude-opus-5", auth_mode: :oauth]
      )

      assert %{"value" => "claude-opus-5"} = row("providers.anthropic", "default_model")
      assert %{"value" => "oauth", "kind" => "choice"} = row("providers.anthropic", "auth_mode")
    end

    # The image tool refuses to run without a saved backend, so the row must not
    # name one it would not call.
    test "an image backend never chosen reads as not set" do
      Application.put_env(:fermix_core, :tools, generate_image: [model: "gpt-image-2"])

      assert %{"value" => ""} = row("generate_image", "image_backend")
      assert %{"value" => "gpt-image-2", "options" => []} = row("generate_image", "image_model")
      refute Enum.any?(rows("generate_image"), &(&1["kind"] == "secret"))
    end

    # The picker's value is the model in force, so a provider nobody has chosen
    # a model for still shows the one the daemon will call.
    test "a model row names the catalog default until a model is chosen" do
      Application.put_env(:fermix_core, :providers, [])

      for descriptor <- Descriptor.all() do
        assert %{"value" => value} = row("providers.#{descriptor.id}", "default_model")
        assert value == ModelCatalog.default_model_for(descriptor.id)
      end
    end

    # Every app draws its model picker from this row, and the goldens only
    # illustrate it, so this is where the catalog and the wire are held to one
    # list: a model added to `ModelCatalog` reaches every app with no change
    # there.
    test "a model row offers exactly the catalog" do
      for descriptor <- Descriptor.all() do
        expected =
          descriptor.id
          |> ModelCatalog.models_for()
          |> Enum.map(&Row.option(&1.id, &1.label))

        assert row("providers.#{descriptor.id}", "default_model")["options"] == expected,
               "providers.#{descriptor.id} offers models the catalog does not"
      end
    end

    # The macOS app draws its model picker from these options, so a catalog
    # model reaches the app only if it is published here.
    test "a model row offers the newest catalog models to the app" do
      published = fn section ->
        section |> row("default_model") |> Map.fetch!("options") |> Enum.map(& &1["value"])
      end

      assert "claude-opus-5-5" in published.("providers.anthropic")
      assert "claude-sonnet-5-5" in published.("providers.anthropic")
      assert "claude-fable-5-2" in published.("providers.anthropic")
      assert "grok-4.7" in published.("providers.xai")

      assert [
               "gpt-6.3-astra",
               "gpt-6.2-astra",
               "gpt-6.2-sol",
               "gpt-6.1-sol",
               "gpt-6.1-terra",
               "gpt-6-luna"
             ] -- published.("providers.openai") == []

      refute "gpt-6-sol" in published.("providers.openai")

      assert [
               "anthropic/claude-sonnet-5.5",
               "anthropic/claude-fable-5.2",
               "anthropic/claude-fable-5.1",
               "anthropic/claude-opus-5.5",
               "openai/gpt-6-astra",
               "openai/gpt-6.3-astra",
               "openai/gpt-6.2-astra",
               "openai/gpt-6.2-sol",
               "openai/gpt-6.1-sol",
               "openai/gpt-6.1-terra",
               "openai/gpt-6-luna",
               "x-ai/grok-4.7"
             ] -- published.("providers.openrouter") == []

      refute "openai/gpt-6-sol" in published.("providers.openrouter")
      assert "grok-4-7" in published.("providers.venice")

      assert [
               "anthropic/claude-fable-5.2",
               "openai/gpt-6.3-astra",
               "openai/gpt-6.2-astra",
               "openai/gpt-6.2-sol",
               "spacexai/grok-4.7"
             ] -- published.("providers.vercel") == []
    end

    # Fast mode is a per-provider toggle, off until turned on, published only by
    # the providers whose requests can carry it, with no note under it.
    test "OpenAI and Anthropic publish a fast mode toggle with no note, off by default, and no other provider does" do
      Application.put_env(:fermix_core, :providers, [])

      for id <- [:openai, :anthropic] do
        keys = Enum.map(rows("providers.#{id}"), & &1["key"])
        assert List.last(keys) == "fast", "providers.#{id}: #{inspect(keys)}"

        fast = row("providers.#{id}", "fast")
        assert fast["kind"] == "toggle"
        assert fast["label"] == "Fast mode"
        assert fast["footer"] == nil
        assert fast["value"] == false
        assert fast["restart"] == true
      end

      for descriptor <- Descriptor.all(), descriptor.id not in [:openai, :anthropic] do
        keys = Enum.map(rows("providers.#{descriptor.id}"), & &1["key"])
        refute "fast" in keys, "providers.#{descriptor.id}: #{inspect(keys)}"
      end
    end

    # OpenAI Codex lists the signed-in account's models live: its model row
    # offers nothing shipped, holds the empty value until a model is chosen,
    # and fast mode is retired, so no toggle is published.
    test "the openai_codex section offers no shipped models and no fast toggle" do
      Application.put_env(:fermix_core, :providers, openai_codex: [fast: true])
      model = row("providers.openai_codex", "default_model")

      assert model["options"] == []
      assert model["value"] == ""

      assert Enum.map(rows("providers.openai_codex"), & &1["key"]) == [
               "default_model",
               "reasoning_effort"
             ]
    end

    # The explanation behind the model row's info control is the descriptor's,
    # so the one provider that declares it publishes it and every other one
    # publishes null. A branch on the provider id here would be a second place
    # the sentence lives, and the two would drift.
    test "a model row publishes exactly the explanation its descriptor declares" do
      for descriptor <- Descriptor.all() do
        section = "providers.#{descriptor.id}"

        assert row(section, "default_model")["info"] == descriptor.model_info,
               "#{section} publishes an explanation its descriptor does not declare"
      end

      assert row("providers.venice", "default_model")["info"] =~ "Private models"
      assert row("providers.openai", "default_model")["info"] == nil
    end

    test "a single-mode provider publishes no auth-mode row" do
      keys = Enum.map(rows("providers.openai"), & &1["key"])

      refute "auth_mode" in keys
      assert "openai_api_key" in keys
    end

    test "a number row publishes its own bounds, so no front-end invents them" do
      assert %{"min" => 0.1, "max" => 1.0, "step" => 0.01, "format" => "percent"} =
               row("memory", "compaction_threshold")

      assert %{"min" => 0, "step" => 1, "unit" => "hours"} =
               row("memory", "review_interval_hours")
    end
  end

  # The voice section is the one section whose row list depends on a value inside
  # itself: the model decides which engine is in force, and the engine decides
  # which voices exist, whether reasoning effort is a setting at all, and whether
  # the backend that answers is worth naming. A client renders whichever list it
  # is handed, so the engine-scoped half is pinned here rather than trusted.
  # On-device speech runs only where this build pins a sidecar for the machine.
  # It is offered and disabled rather than hidden, so a pane says why, and the
  # write refuses the disabled choice instead of trusting every client to grey
  # it out.
  describe "the on-device transcription option" do
    @backend_rows [
      {"transcription", "transcription_backend"},
      {"meetings", "meetings_transcription_backend"}
    ]

    # The shipped posture: picking on-device downloads a speech model on the
    # spot, a flow that has not been proven, so no pane lists the choice.
    test "is not published at all while this build does not offer it" do
      put_transcription(backend: "openai")

      for {section, key} <- @backend_rows do
        refute local_option(section, key, pinned()),
               "#{section}/#{key} publishes a choice setup does not offer"
      end
    end

    # A configuration that already names it keeps transcribing on-device, so the
    # pane shows what is in force rather than a picker with nothing selected.
    test "is shown, disabled, where a configuration already names it" do
      put_transcription(backend: "local")
      put_meetings(transcription_backend: "local")

      for {section, key} <- @backend_rows do
        option = local_option(section, key, pinned())

        assert option["label"] == "On this device"
        assert option["disabled"] == true
        assert option["hint"] == LocalTranscription.unoffered_message()
        assert Copy.violations(option["hint"], :prose) == []
      end
    end

    test "is offered by name once the build offers it, on a machine with a sidecar" do
      put_transcription(backend: "openai", local_offered: true)

      for {section, key} <- @backend_rows do
        option = local_option(section, key, pinned())

        assert option["label"] == "On this device"
        assert option["disabled"] == false
        assert option["hint"] == nil
      end
    end

    test "is disabled, with the machine's own reason, where it is offered but has no sidecar" do
      put_transcription(backend: "openai", local_offered: true)

      for {section, key} <- @backend_rows do
        option = local_option(section, key, releases: %{})

        assert option["disabled"] == true
        assert option["hint"] == SttInstaller.error_message(:no_release_pinned)
        assert Copy.violations(option["hint"], :prose) == []
      end
    end

    # A dictation whose provider cannot be used offers the first other one that
    # can, in this order.
    test "the ones that can dictate are listed in the order a dictation offers them" do
      keys = [openai_api_key: "a-key", xai_api_key: "a-key", deepgram_api_key: "a-key"]
      put_transcription([backend: "openai"] ++ keys)
      ready = for {name, _module} <- Transcription.live_ready_backends(), do: to_string(name)
      assert option_values("dictation", "dictation_backend") == ["" | ready]
    end

    test "the write refuses a disabled option in the reason's own words" do
      put_transcription(backend: "local")
      row = backend_row("transcription", "transcription_backend", pinned())

      assert AnswerMap.answer("transcription", row, "local") ==
               {:error, LocalTranscription.unoffered_message()}

      assert AnswerMap.answer("transcription", row, "deepgram") ==
               {:ok, {:transcription_backend, "deepgram"}}
    end

    # Nothing published, nothing writable: the generic refusal is what a client
    # asking for an unlisted value gets.
    test "the write refuses it outright where it is not published" do
      put_transcription(backend: "openai")
      row = backend_row("transcription", "transcription_backend", pinned())

      assert AnswerMap.answer("transcription", row, "local") ==
               {:error, "This setting takes one of its published values."}
    end
  end

  describe "the dictation section" do
    test "is one row that follows voice notes until a provider of its own is chosen" do
      put_transcription(backend: "openai")

      assert [%{"key" => "dictation_backend", "value" => "", "footer" => nil} = row] =
               rows("dictation")

      assert row["label"] == "Dictate with"
      refute row["restart"]

      assert Enum.map(row["options"], & &1["label"]) ==
               ["Same as voice notes", "Deepgram", "OpenAI", "SpaceXAI"]
    end

    test "never offers the on-device backend, which cannot write words live" do
      put_transcription(backend: "local", local_offered: true)
      refute "local" in option_values("dictation", "dictation_backend")

      assert row("dictation", "dictation_backend")["footer"] ==
               "On-device transcription cannot dictate live. Choose another."

      put_transcription(backend: "local", dictation_backend: "deepgram")
      assert row("dictation", "dictation_backend")["footer"] == nil
    end

    test "asks for a key only of a provider voice notes does not use" do
      put_transcription(backend: "openai", dictation_backend: "openai")
      assert Enum.map(rows("dictation"), & &1["key"]) == ["dictation_backend"]

      for {chosen, key} <- [
            {"deepgram", "deepgram_api_key"},
            {"xai", "transcription_xai_api_key"}
          ] do
        put_transcription(backend: "openai", dictation_backend: chosen)
        assert Enum.map(rows("dictation"), & &1["key"]) == ["dictation_backend", key]
        refute key in Enum.map(rows("transcription"), & &1["key"])
      end
    end

    test "a choice is written, read back, and taken back with the blank one" do
      put_transcription(backend: "openai", model: "whisper-1")

      assert {:ok, result} =
               Settings.apply("dictation", %{"dictation_backend" => "deepgram"})

      assert result["applied"] == ["dictation_backend"]
      assert result["side_effects"] == []
      assert %{"value" => "deepgram"} = row("dictation", "dictation_backend")

      transcription = Application.get_env(:fermix_core, :transcription)
      assert transcription[:backend] == "openai"
      assert transcription[:model] == "whisper-1"

      assert {:ok, _result} = Settings.apply("dictation", %{"dictation_backend" => ""})
      assert %{"value" => ""} = row("dictation", "dictation_backend")

      refute Keyword.has_key?(
               Application.get_env(:fermix_core, :transcription),
               :dictation_backend
             )
    end
  end

  # The owner asked for a page no longer than it is (2026-12-25): a row's
  # description is one line under it, whatever the page is set to. 66 characters
  # fit in the Mac app's smallest window.
  describe "the descriptions on the Voice page" do
    @one_line 66

    test "are one line each, under every engine and every provider" do
      for engine <- ~w(openai_realtime openai_live xai_realtime),
          backend <- ~w(openai xai deepgram local),
          dictation <- ["", "openai", "xai", "deepgram"] do
        Application.put_env(:fermix_core, :realtime, enabled: true, engine: engine)
        put_transcription(backend: backend, dictation_backend: dictation)

        for section <- ~w(realtime transcription dictation meetings accessories),
            %{"footer" => footer, "key" => key} when is_binary(footer) <- rows(section) do
          assert String.length(footer) <= @one_line, "#{key}: #{footer}"
          assert Copy.violations(footer, :prose) == []
        end
      end
    end
  end

  describe "the voice section under each engine" do
    test "the default engine publishes the effort row and no engine row" do
      Application.put_env(:fermix_core, :realtime, enabled: true)

      keys = Enum.map(rows("realtime"), & &1["key"])

      assert keys == [
               "realtime_enabled",
               "realtime_model",
               "realtime_voice",
               "realtime_reasoning_effort",
               "realtime_screen_share",
               "openai_api_key",
               "realtime_max_session_minutes",
               "realtime_persist_transcripts"
             ]

      assert %{"value" => "gpt-realtime-2"} = row("realtime", "realtime_model")
      assert option_values("realtime", "realtime_voice") == RealtimeConfig.valid_voices()
    end

    # One combined menu, both catalogs, under either engine: the model IS the
    # engine choice, so a client that published only the engine in force would
    # leave an operator with no way to reach the other one.
    test "the model row is one list of both catalogs, each option naming its engine" do
      Application.put_env(:fermix_core, :realtime, enabled: true)

      assert option_values("realtime", "realtime_model") == RealtimeConfig.all_models()

      labels =
        "realtime" |> row("realtime_model") |> Map.fetch!("options") |> Enum.map(& &1["label"])

      assert labels == [
               "gpt-realtime-2.1-mini · Realtime, integrated tools",
               "gpt-realtime-2.1 · Realtime, integrated tools",
               "gpt-realtime-2 · Realtime, integrated tools",
               "gpt-live-1.2 · Live, with your Fermix agent",
               "gpt-live-1.1 · Live, with your Fermix agent",
               "gpt-live-1 · Live, with your Fermix agent",
               "grok-voice-3.0 · Grok, with your Fermix agent"
             ]
    end

    # The model's own names say who speaks and who answers (`option["label"]`),
    # so what is left to say is what the two task engines cost by (M70 §06).
    test "the model row says which engines bill by the minute" do
      Application.put_env(:fermix_core, :realtime, enabled: true)

      assert %{"footer" => nil} = row("realtime", "realtime_enabled")

      assert %{"footer" => "Live and Grok bill by the minute."} =
               row("realtime", "realtime_model")
    end

    test "the Live engine publishes Live's voices and no reasoning effort row" do
      Application.put_env(:fermix_core, :realtime,
        enabled: true,
        engine: "openai_live",
        model: "gpt-live-1"
      )

      keys = Enum.map(rows("realtime"), & &1["key"])

      assert keys == [
               "realtime_enabled",
               "realtime_model",
               "realtime_voice",
               "realtime_backend",
               "realtime_conversation",
               "realtime_camera_share",
               "realtime_screen_share",
               "openai_api_key",
               "realtime_max_session_minutes",
               "realtime_persist_transcripts"
             ]

      assert option_values("realtime", "realtime_model") == RealtimeConfig.all_models()

      assert option_values("realtime", "realtime_voice") ==
               RealtimeConfig.valid_voices("openai_live")

      assert "beacon" in option_values("realtime", "realtime_voice")
    end

    # Live speaks and the operator's own primary provider answers. The row is
    # read-only because it is a statement about the Providers pane, and
    # `settings.apply` refuses it rather than offering a control that cannot save.
    test "the Live engine names the primary route in a read-only backend row" do
      Application.put_env(:fermix_core, :providers,
        openai: [primary: true, default_model: "gpt-5.4"]
      )

      Application.put_env(:fermix_core, :realtime,
        enabled: true,
        engine: "openai_live",
        model: "gpt-live-1"
      )

      assert %{"kind" => "text", "read_only" => true, "label" => "Backend", "value" => value} =
               row("realtime", "realtime_backend")

      assert value == "OpenAI · gpt-5.4"

      assert {:error, {:invalid_params, "realtime_backend", _sentence}} =
               Settings.apply("realtime", %{"realtime_backend" => "anything"})
    end

    test "a host that has never chosen a primary provider says so rather than guessing" do
      Application.put_env(:fermix_core, :providers, [])
      Application.put_env(:fermix_core, :agent, [])

      Application.put_env(:fermix_core, :realtime,
        enabled: true,
        engine: "openai_live",
        model: "gpt-live-1"
      )

      assert %{"value" => "Not configured"} = row("realtime", "realtime_backend")
    end

    # M56 §5 and §6: one row under Live says whether a call's hand-offs run in
    # the chat's conversation. Absent in the file means the chat, so the row
    # shows the value in force rather than a blank.
    test "the Live engine says whether voice calls join the chat, the chat by default" do
      Application.put_env(:fermix_core, :realtime,
        enabled: true,
        engine: "openai_live",
        model: "gpt-live-1"
      )

      assert %{
               "kind" => "choice",
               "label" => "Voice calls join the chat",
               "value" => "chat",
               "read_only" => false
             } = row("realtime", "realtime_conversation")

      assert option_values("realtime", "realtime_conversation") == ["chat", "private"]
    end

    test "choosing a private call writes the key and reads back" do
      Application.put_env(:fermix_core, :realtime,
        enabled: true,
        engine: "openai_live",
        model: "gpt-live-1"
      )

      assert {:ok, result} = Settings.apply("realtime", %{"realtime_conversation" => "private"})

      assert result["applied"] == ["realtime_conversation"]
      assert result["side_effects"] == []
      assert Keyword.get(Application.get_env(:fermix_core, :realtime), :conversation) == "private"
      assert %{"value" => "private"} = row("realtime", "realtime_conversation")

      assert {:error, {:invalid_params, "realtime_conversation", _sentence}} =
               Settings.apply("realtime", %{"realtime_conversation" => "shared"})
    end

    test "the Realtime engine publishes no conversation row" do
      Application.put_env(:fermix_core, :realtime, enabled: true, engine: "openai_realtime")

      refute "realtime_conversation" in Enum.map(rows("realtime"), & &1["key"])
    end

    # M87 Phase 2, M117: a call from the phone or the Mac may share a camera,
    # and one from the Mac its screen, once the owner turns it on in the call.
    # Only a task engine's hand-offs carry the picture, so only a task engine
    # publishes the switches, each on until someone turns it off. The screen
    # switch names no kind of computer: a Linux daemon publishes it too.
    test "each task engine publishes the camera and screen switches, on by default" do
      for engine <- ~w(openai_live xai_realtime) do
        Application.put_env(:fermix_core, :realtime, enabled: true, engine: engine)

        assert %{
                 "kind" => "toggle",
                 "label" => "Share a camera",
                 "footer" => "Only while it is on in a call. No picture is kept.",
                 "value" => true,
                 "read_only" => false
               } = row("realtime", "realtime_camera_share")

        assert %{
                 "kind" => "toggle",
                 "label" => "Share your screen",
                 "footer" => "Only while you share it in a call. No picture is kept.",
                 "value" => true,
                 "read_only" => false
               } = row("realtime", "realtime_screen_share")
      end
    end

    test "turning the screen switch off writes the key and reads back, on every engine" do
      for {engine, model} <- [
            {"openai_live", "gpt-live-1"},
            {"xai_realtime", "grok-voice-3.0"},
            {"openai_realtime", "gpt-realtime-2"}
          ] do
        Application.put_env(:fermix_core, :realtime, enabled: true, engine: engine, model: model)

        assert {:ok, result} = Settings.apply("realtime", %{"realtime_screen_share" => false})

        assert result["applied"] == ["realtime_screen_share"]
        assert result["side_effects"] == []
        assert Keyword.get(Application.get_env(:fermix_core, :realtime), :screen_share) == false
        assert %{"value" => false} = row("realtime", "realtime_screen_share")
      end
    end

    test "turning the camera switch off writes the key and reads back" do
      Application.put_env(:fermix_core, :realtime,
        enabled: true,
        engine: "openai_live",
        model: "gpt-live-1"
      )

      assert {:ok, result} = Settings.apply("realtime", %{"realtime_camera_share" => false})

      assert result["applied"] == ["realtime_camera_share"]
      assert result["side_effects"] == []
      assert Keyword.get(Application.get_env(:fermix_core, :realtime), :camera_share) == false
      assert %{"value" => false} = row("realtime", "realtime_camera_share")
    end

    # One key, one switch on every engine (M117): under the Realtime engine it
    # is its own screen feed's off switch (M9.5), so an owner whose earlier
    # move to Grok saved it off can turn it back on without editing the file.
    test "the Realtime engine publishes its screen switch and no camera switch" do
      Application.put_env(:fermix_core, :realtime, enabled: true, engine: "openai_realtime")

      keys = Enum.map(rows("realtime"), & &1["key"])
      refute "realtime_camera_share" in keys

      assert %{
               "kind" => "toggle",
               "label" => "Share your screen",
               "footer" => "Only when you ask for it in a call. It needs computer use.",
               "value" => true,
               "read_only" => false
             } = row("realtime", "realtime_screen_share")

      assert {:error, {:invalid_params, "realtime_camera_share", _sentence}} =
               Settings.apply("realtime", %{"realtime_camera_share" => true})
    end

    # M70 §06: Grok is a task engine like Live, so it publishes the same backend
    # and conversation rows, its own voices, and the SpaceXAI provider's key slot
    # in place of OpenAI's.
    test "the Grok engine publishes the task-engine rows and the SpaceXAI key" do
      Application.put_env(:fermix_core, :providers,
        openai: [primary: true, default_model: "gpt-5.4", api_key: "sk-test"]
      )

      Application.put_env(:fermix_core, :realtime, enabled: true, engine: "xai_realtime")

      assert Enum.map(rows("realtime"), & &1["key"]) == [
               "realtime_enabled",
               "realtime_model",
               "realtime_voice",
               "realtime_backend",
               "realtime_conversation",
               "realtime_camera_share",
               "realtime_screen_share",
               "xai_api_key",
               "realtime_max_session_minutes",
               "realtime_persist_transcripts"
             ]

      assert %{"value" => "grok-voice-3.0"} = row("realtime", "realtime_model")
      assert option_values("realtime", "realtime_voice") == ~w(eve ara rex sal leo)
      assert %{"value" => "eve"} = row("realtime", "realtime_voice")

      assert %{
               "read_only" => true,
               "value" => "OpenAI · gpt-5.4",
               "footer" => "Grok speaks and this answers. Change it in Providers."
             } = row("realtime", "realtime_backend")

      assert %{"value" => "chat"} = row("realtime", "realtime_conversation")

      assert %{
               "kind" => "secret",
               "label" => "SpaceXAI key",
               "footer" => "The key the SpaceXAI provider uses. A sign-in is not enough.",
               "present" => false
             } = row("realtime", "xai_api_key")

      Application.put_env(:fermix_core, :providers, xai: [api_key: "xai-test"])

      assert %{"present" => true} = row("realtime", "xai_api_key")
    end

    test "the Live backend row keeps naming Live as the engine that speaks" do
      Application.put_env(:fermix_core, :realtime, enabled: true, engine: "openai_live")

      assert %{"footer" => "Live speaks and this answers. Change it in Providers."} =
               row("realtime", "realtime_backend")
    end
  end

  # Choosing a model of the other engine is the one write in this pane that
  # carries other keys with it: Live refuses the Realtime-only settings at the
  # configuration boundary, and a Realtime engine left on a Live model refuses
  # too. Answering the operator's choice with a validation error is the defect
  # these cases exist for.
  describe "switching the voice engine through the model" do
    test "choosing a Live model moves the engine and drops the Realtime-only settings" do
      Application.put_env(:fermix_core, :realtime,
        enabled: true,
        engine: "openai_realtime",
        model: "gpt-realtime-2",
        reasoning_effort: "high",
        voice: "marin"
      )

      assert {:ok, result} =
               Settings.apply("realtime", %{"realtime_model" => "gpt-live-1"})

      realtime = Application.get_env(:fermix_core, :realtime)

      assert Keyword.get(realtime, :engine) == "openai_live"
      assert Keyword.get(realtime, :model) == "gpt-live-1"
      refute Keyword.has_key?(realtime, :reasoning_effort)

      assert Enum.sort(result["applied"]) == [
               "realtime_camera_share",
               "realtime_engine",
               "realtime_model",
               "realtime_reasoning_effort"
             ]

      assert "The engine changed to Live, with your Fermix agent." in result["side_effects"]

      assert "Camera sharing during calls was turned on because this engine uses it." in result[
               "side_effects"
             ]

      assert "Reasoning effort was removed because this engine does not use it." in result[
               "side_effects"
             ]
    end

    test "choosing a Realtime model moves back and restores a reasoning effort" do
      Application.put_env(:fermix_core, :realtime,
        enabled: true,
        engine: "openai_live",
        model: "gpt-live-1",
        voice: "marin"
      )

      assert {:ok, result} =
               Settings.apply("realtime", %{"realtime_model" => "gpt-realtime-2.1"})

      realtime = Application.get_env(:fermix_core, :realtime)

      assert Keyword.get(realtime, :engine) == "openai_realtime"
      assert Keyword.get(realtime, :model) == "gpt-realtime-2.1"
      assert Keyword.get(realtime, :reasoning_effort) == "low"

      assert "realtime_engine" in result["applied"]
      assert "realtime_reasoning_effort" in result["applied"]
      assert "The engine changed to Realtime, integrated tools." in result["side_effects"]

      assert "Reasoning effort was restored because this engine uses it." in result[
               "side_effects"
             ]
    end

    # The engine stopped being a row when it became a consequence of the model,
    # and a key this section does not publish is refused by its own name rather
    # than written from a vocabulary no pane renders.
    test "an engine sent explicitly is refused by name as a setting this section has not got" do
      Application.put_env(:fermix_core, :realtime, enabled: true, engine: "openai_realtime")

      assert {:error, {:invalid_params, "realtime_engine", sentence}} =
               Settings.apply("realtime", %{"realtime_engine" => "openai_live"})

      assert sentence == "This section has no setting by that name."
      assert Keyword.get(Application.get_env(:fermix_core, :realtime), :engine) != "openai_live"
    end

    # A voice is a voice under both engines, so nothing is derived and the
    # operator is told nothing they did not do.
    test "a change that is not an engine switch derives nothing" do
      Application.put_env(:fermix_core, :realtime,
        enabled: true,
        engine: "openai_realtime",
        model: "gpt-realtime-2",
        reasoning_effort: "low",
        voice: "marin"
      )

      assert {:ok, result} = Settings.apply("realtime", %{"realtime_voice" => "cedar"})

      assert result["applied"] == ["realtime_voice"]
      assert result["side_effects"] == []
    end

    # Live ships every Realtime voice plus twelve of its own, so the return
    # journey is the one that can strand a voice. The snap is a change the
    # operator did not type, so it is named exactly as the model is.
    test "returning to Realtime snaps a Live-only voice and names the row it moved" do
      Application.put_env(:fermix_core, :realtime,
        enabled: true,
        engine: "openai_live",
        model: "gpt-live-1",
        voice: "beacon"
      )

      assert {:ok, result} =
               Settings.apply("realtime", %{"realtime_model" => "gpt-realtime-2"})

      realtime = Application.get_env(:fermix_core, :realtime)

      assert Keyword.get(realtime, :voice) == "marin"
      assert "realtime_voice" in result["applied"]
      assert "The voice changed to marin." in result["side_effects"]
      assert %{"value" => "marin"} = row("realtime", "realtime_voice")
    end

    # The setting is Live-only and refused under Realtime, so the switch drops
    # it, and says so: a private call quietly becoming a chat call on the way
    # back is a change the owner did not type.
    test "choosing a Realtime model drops a chosen conversation and names it" do
      Application.put_env(:fermix_core, :realtime,
        enabled: true,
        engine: "openai_live",
        model: "gpt-live-1",
        voice: "marin",
        conversation: "private"
      )

      assert {:ok, result} =
               Settings.apply("realtime", %{"realtime_model" => "gpt-realtime-2"})

      refute Keyword.has_key?(Application.get_env(:fermix_core, :realtime), :conversation)
      assert "realtime_conversation" in result["applied"]

      assert "Whether voice calls join the chat was reset because this engine does not use it." in result[
               "side_effects"
             ]
    end

    test "a voice both engines ship survives the switch and is never named" do
      Application.put_env(:fermix_core, :realtime,
        enabled: true,
        engine: "openai_realtime",
        model: "gpt-realtime-2",
        reasoning_effort: "low",
        voice: "cedar"
      )

      assert {:ok, result} = Settings.apply("realtime", %{"realtime_model" => "gpt-live-1"})

      assert Keyword.get(Application.get_env(:fermix_core, :realtime), :voice) == "cedar"
      refute "realtime_voice" in result["applied"]
      refute Enum.any?(result["side_effects"], &(&1 =~ "The voice changed"))
    end

    # M70 §06: a model of another provider moves the provider with the engine,
    # resets a voice the new engine does not ship, turns off the screen sharing
    # Grok cannot do, and keeps the conversation, time limit and transcript choices.
    # Each change the operator did not type is named.
    test "Live to Grok to Realtime moves provider and voice, and says so",
         %{home: home} do
      Application.put_env(:fermix_core, :realtime,
        enabled: true,
        engine: "openai_live",
        model: "gpt-live-1",
        voice: "beacon",
        conversation: "private",
        max_session_minutes: 30,
        persist_transcripts: true
      )

      assert {:ok, grok} = Settings.apply("realtime", %{"realtime_model" => "grok-voice-3.0"})

      realtime = Application.get_env(:fermix_core, :realtime)

      assert Keyword.take(realtime, [:provider, :engine, :model, :voice, :screen_share]) == [
               provider: "xai",
               engine: "xai_realtime",
               model: "grok-voice-3.0",
               voice: "eve",
               screen_share: true
             ]

      assert Keyword.get(realtime, :conversation) == "private"
      assert Keyword.get(realtime, :max_session_minutes) == 30
      assert Keyword.get(realtime, :persist_transcripts) == true

      assert Enum.sort(grok["applied"]) == ["realtime_engine", "realtime_model", "realtime_voice"]

      assert grok["side_effects"] == [
               "The engine changed to Grok, with your Fermix agent.",
               "The voice changed to eve."
             ]

      assert {:ok, persisted} = ConfigStore.load_runtime_config()

      assert persisted.fermix_core |> Keyword.get(:realtime) |> RealtimeConfig.normalize() ==
               RealtimeConfig.current()

      assert File.read!(Path.join(home, "config.toml")) =~ ~s(provider = "xai")

      assert {:ok, realtime_result} =
               Settings.apply("realtime", %{"realtime_model" => "gpt-realtime-2"})

      back = Application.get_env(:fermix_core, :realtime)

      assert Keyword.get(back, :provider) == "openai"
      assert Keyword.get(back, :engine) == "openai_realtime"
      assert Keyword.get(back, :voice) == "marin"
      assert Keyword.get(back, :reasoning_effort) == "low"
      # Screen sharing is the owner's on every engine, so no move changes it.
      assert Keyword.get(back, :screen_share) == true
      refute Keyword.has_key?(back, :conversation)
      refute Keyword.has_key?(back, :camera_share)
      assert Keyword.get(back, :max_session_minutes) == 30
      assert Keyword.get(back, :persist_transcripts) == true

      assert Enum.sort(realtime_result["applied"]) == [
               "realtime_camera_share",
               "realtime_conversation",
               "realtime_engine",
               "realtime_model",
               "realtime_reasoning_effort",
               "realtime_voice"
             ]

      assert realtime_result["side_effects"] == [
               "The engine changed to Realtime, integrated tools.",
               "The voice changed to marin.",
               "Reasoning effort was restored because this engine uses it.",
               "Whether voice calls join the chat was reset because this engine does not use it.",
               "Camera sharing during calls was removed because this engine does not use it."
             ]

      assert {:ok, reloaded} = ConfigStore.load_runtime_config()

      assert reloaded.fermix_core |> Keyword.get(:realtime) |> RealtimeConfig.normalize() ==
               RealtimeConfig.current()
    end

    # The combined menu is the whole value space, so a slug no engine ships is
    # still refused against the published options rather than reaching the
    # configuration boundary.
    # M117: screen sharing is the owner's on every engine, so a switch turned
    # off on Grok stays off through every move, and no move speaks of it.
    test "a screen switch turned off stays off through every move, and is no news" do
      Application.put_env(:fermix_core, :realtime,
        enabled: true,
        engine: "xai_realtime",
        model: "grok-voice-3.0",
        voice: "eve",
        screen_share: false
      )

      for model <- ["gpt-live-1", "gpt-realtime-2", "grok-voice-3.0"] do
        assert {:ok, result} = Settings.apply("realtime", %{"realtime_model" => model})

        assert Keyword.get(Application.get_env(:fermix_core, :realtime), :screen_share) == false
        refute Enum.any?(result["side_effects"], &(&1 =~ "creen sharing"))
        refute "realtime_screen_share" in result["applied"]
      end
    end

    # The owner's camera switch is a task-engine setting: a move between Live
    # and Grok keeps it as it was and says nothing, and only the move onto the
    # Realtime engine, which takes no calls from the phone, drops it.
    test "Live to Grok keeps a camera switch turned off, and says nothing of it" do
      Application.put_env(:fermix_core, :realtime,
        enabled: true,
        engine: "openai_live",
        model: "gpt-live-1",
        voice: "marin",
        camera_share: false
      )

      assert {:ok, result} = Settings.apply("realtime", %{"realtime_model" => "grok-voice-3.0"})

      assert Keyword.get(Application.get_env(:fermix_core, :realtime), :camera_share) == false
      refute "realtime_camera_share" in result["applied"]
      refute Enum.any?(result["side_effects"], &(&1 =~ "camera"))
    end

    test "Live to Realtime drops a camera switch turned off, and names it" do
      Application.put_env(:fermix_core, :realtime,
        enabled: true,
        engine: "openai_live",
        model: "gpt-live-1",
        voice: "marin",
        camera_share: false
      )

      assert {:ok, result} =
               Settings.apply("realtime", %{"realtime_model" => "gpt-realtime-2"})

      refute Keyword.has_key?(Application.get_env(:fermix_core, :realtime), :camera_share)
      assert "realtime_camera_share" in result["applied"]

      assert "Camera sharing during calls was removed because this engine does not use it." in result[
               "side_effects"
             ]
    end

    test "a model no engine ships is refused against the published options" do
      Application.put_env(:fermix_core, :realtime, enabled: true, engine: "openai_realtime")

      assert {:error, {:invalid_params, "realtime_model", sentence}} =
               Settings.apply("realtime", %{"realtime_model" => "gpt-realtime-9"})

      assert sentence =~ "published values"
    end
  end

  describe "applying a change" do
    test "writes the value and answers with the restart and readiness state" do
      assert {:ok, result} = Settings.apply("memory", %{"review_interval_hours" => 6})

      assert result["applied"] == ["review_interval_hours"]
      assert %{"required" => _required, "reasons" => _reasons} = result["restart"]
      assert %{"status" => _status, "failure_count" => _count} = result["readiness"]
      assert result["side_effects"] == []

      assert Application.get_env(:fermix_core, :memory)[:review_interval_hours] == 6
    end

    test "a boot-bound change is reported with the daemon's own reason sentence" do
      assert {:ok, result} = Settings.apply("realtime", %{"realtime_enabled" => true})

      assert result["restart"]["required"]
      assert Enum.any?(result["restart"]["reasons"], &(&1["section"] == "realtime"))
      assert Enum.all?(result["restart"]["reasons"], &String.ends_with?(&1["sentence"], "."))
    end

    test "a channel enable answer is the last word, so pausing is not deleting" do
      assert {:ok, _result} = Settings.apply("channels.telegram", %{"telegram_enabled" => false})

      refute Readiness.channel_enabled?(:telegram)
      assert %{"value" => false} = row("channels.telegram", "telegram_enabled")
    end

    test "a provider model persists and reads back without changing the primary's model" do
      Application.put_env(:fermix_core, :providers,
        openai: [primary: true, default_model: "gpt-5.4"],
        anthropic: []
      )

      assert {:ok, _result} =
               Settings.apply("providers.anthropic", %{"default_model" => "claude-sonnet-5"})

      providers = Application.get_env(:fermix_core, :providers)
      assert providers[:anthropic][:default_model] == "claude-sonnet-5"
      assert providers[:openai][:default_model] == "gpt-5.4"
      assert %{"value" => "claude-sonnet-5"} = row("providers.anthropic", "default_model")

      assert {:ok, persisted} = ConfigStore.load_runtime_config()
      assert persisted[:fermix_core][:providers][:anthropic][:default_model] == "claude-sonnet-5"
      assert persisted[:fermix_core][:providers][:openai][:default_model] == "gpt-5.4"

      assert {:ok, _result} = Settings.reload()
      assert %{"value" => "claude-sonnet-5"} = row("providers.anthropic", "default_model")
    end

    test "fast mode persists to the edited provider and reads back" do
      Application.put_env(:fermix_core, :providers,
        openai: [primary: true, default_model: "gpt-6.2-sol"],
        anthropic: []
      )

      assert {:ok, _result} = Settings.apply("providers.anthropic", %{"fast" => true})

      providers = Application.get_env(:fermix_core, :providers)
      assert providers[:anthropic][:fast] == true
      refute Keyword.has_key?(providers[:openai], :fast)
      assert %{"value" => true} = row("providers.anthropic", "fast")

      assert {:ok, persisted} = ConfigStore.load_runtime_config()
      assert persisted[:fermix_core][:providers][:anthropic][:fast] == true

      assert {:ok, _result} = Settings.reload()
      assert %{"value" => true} = row("providers.anthropic", "fast")

      assert {:ok, _result} = Settings.apply("providers.anthropic", %{"fast" => false})
      assert %{"value" => false} = row("providers.anthropic", "fast")
    end

    test "auth-mode changes persist and read back while preserving an existing API key" do
      Application.put_env(:fermix_core, :providers, anthropic: [auth_mode: :api_key])
      Application.put_env(:fermix_core, :personalization, [])
      assert {:ok, _result} = Secrets.set("anthropic_api_key", "kept-test-key")

      assert {:ok, _result} = Settings.apply("providers.anthropic", %{"auth_mode" => "oauth"})
      assert %{"value" => "oauth"} = row("providers.anthropic", "auth_mode")
      assert {:ok, persisted} = ConfigStore.load_runtime_config()
      assert persisted[:fermix_core][:providers][:anthropic][:auth_mode] == :oauth
      assert {:ok, "kept-test-key"} = SecretWriter.get(:anthropic_api_key)

      assert {:ok, _result} = Settings.reload()
      assert %{"value" => "oauth"} = row("providers.anthropic", "auth_mode")
      assert {:ok, _result} = Settings.apply("providers.anthropic", %{"auth_mode" => "api_key"})
      assert %{"value" => "api_key"} = row("providers.anthropic", "auth_mode")
      assert %{"present" => true} = row("providers.anthropic", "anthropic_api_key")
      assert {:ok, "kept-test-key"} = SecretWriter.get(:anthropic_api_key)
    end

    test "the sandbox section writes through the sandbox override entry" do
      assert {:ok, _result} =
               Settings.apply("sandbox", %{
                 "sandbox_mode" => "strict",
                 "sandbox_profile" => "bare"
               })

      sandbox = Application.get_env(:fermix_core, :sandbox)
      assert sandbox.mode == :strict
      assert sandbox.commands.profile == :bare
    end

    test "the meetings section writes through the meetings writer" do
      assert {:ok, _result} =
               Settings.apply("meetings", %{"meetings_bot_name" => "Scribe"})

      assert Application.get_env(:fermix_core, :meetings)[:bot_name] == "Scribe"
    end

    # A backend switch snaps the shared model key, and the operator did not type
    # that, so the daemon says it happened in its own words.
    test "a change the operator did not type is named as a side effect" do
      Application.put_env(:fermix_core, :transcription, backend: "openai", model: "whisper-1")

      assert {:ok, result} =
               Settings.apply("transcription", %{"transcription_backend" => "deepgram"})

      assert result["side_effects"] == ["The voice notes model changed to nova-3."]
    end

    test "an unknown key is refused by name rather than ignored" do
      assert {:error, {:invalid_params, "wake_word", sentence}} =
               Settings.apply("realtime", %{"wake_word" => "hey"})

      assert sentence =~ "no setting by that name"
    end

    # Secrets cross the socket in exactly one method. A pane that could write one
    # through a typed value would put it in every params log.
    test "a secret row is refused, and named as a secret" do
      assert {:error, {:invalid_params, "telegram_bot_token", sentence}} =
               Settings.apply("channels.telegram", %{"telegram_bot_token" => "1:abc"})

      assert sentence =~ "secret.set"
    end

    test "a read-only row is refused rather than silently dropped" do
      assert {:error, {:invalid_params, "computer_history_summarizer", _sentence}} =
               Settings.apply("computer_history", %{"computer_history_summarizer" => "local"})
    end

    test "a value of the wrong shape is refused with what the row takes" do
      assert {:error, {:invalid_params, "realtime_enabled", sentence}} =
               Settings.apply("realtime", %{"realtime_enabled" => "yes"})

      assert sentence =~ "true or false"
    end

    # Refused above the bound rather than truncated: a wide selection on a large
    # Applications folder would otherwise approach the parameter ceiling and land
    # as a bare "parameters are invalid" with nothing naming the field.
    test "a list above the published bound is refused by name" do
      apps = Enum.map(1..201, &"com.example.app#{&1}")

      assert {:error, {:invalid_params, "computer_history_apps", sentence}} =
               Settings.apply("computer_history", %{"computer_history_apps" => apps})

      assert sentence =~ "200"
    end

    test "null is refused, because no row this daemon publishes can be cleared" do
      assert {:error, {:invalid_params, "user_name", sentence}} =
               Settings.apply("personalization", %{"user_name" => nil})

      assert sentence =~ "cannot be cleared"
    end

    # The exact sentence, not "non-empty": an off-list word used to reach
    # `String.to_existing_atom/1` in the sandbox writer and come back to the
    # operator as "errors were found at the given arguments: * 1st argument: not
    # an already existing atom", which this assertion passed on happily.
    test "an off-list choice value is refused in the daemon's own words" do
      assert {:error, {:invalid_params, "sandbox_mode", sentence}} =
               Settings.apply("sandbox", %{"sandbox_mode" => "paranoid"})

      assert sentence == "This setting takes one of its published values."
    end

    # `"ok"` is an already-existing atom, so it got past
    # `String.to_existing_atom/1` and reached a function-clause guard instead,
    # which is not rescued and surfaced as `internal_error` — a different
    # failure mode for the same mistake.
    test "an off-list value that happens to be an existing atom is refused the same way" do
      assert {:error, {:invalid_params, "sandbox_mode", sentence}} =
               Settings.apply("sandbox", %{"sandbox_mode" => "ok"})

      assert sentence == "This setting takes one of its published values."
    end

    # No published refusal may carry an Elixir error message, a term or a path.
    test "no choice refusal carries Elixir error text" do
      for value <- ["paranoid", "ok", "Strict", ""] do
        assert {:error, {:invalid_params, "sandbox_mode", sentence}} =
                 Settings.apply("sandbox", %{"sandbox_mode" => value})

        refute sentence =~ "argument"
        refute sentence =~ "{:"
        refute sentence =~ "%{"
      end
    end

    # The two rows whose options are suggestions still take any value, or a
    # native time zone picker could offer only the twenty-one zones the daemon
    # lists inline.
    test "a suggestion row still takes a value that is not among its options" do
      assert {:ok, _result} =
               Settings.apply("personalization", %{"timezone" => "Antarctica/Troll"})

      assert {:ok, _style} =
               Settings.apply("personalization", %{"communication_style" => "Terse, no preamble."})
    end

    # Open loops run unless they are switched off, and the switch is a row both
    # apps show, named for the feature and described under its name. A home
    # with no `[fermix_core.open_loops]` section publishes it on; turning it off
    # writes the disable and turning it on removes it again.
    test "the open-loops switch is published on by default and writes only the disable" do
      Application.put_env(:fermix_core, :open_loops, [])

      assert %{
               "kind" => "toggle",
               "value" => true,
               "label" => "Open loops",
               "footer" =>
                 "Check in on things you plan to do by a date. A check-in arrives in the chat where you mentioned it."
             } = row("personalization", "open_loops_enabled")

      assert {:ok, _result} = Settings.apply("personalization", %{"open_loops_enabled" => false})
      assert %{"value" => false} = row("personalization", "open_loops_enabled")
      assert {:ok, off} = ConfigStore.load_runtime_config()
      assert off[:fermix_core][:open_loops] == [enabled: false]

      assert {:ok, _result} = Settings.apply("personalization", %{"open_loops_enabled" => true})
      assert %{"value" => true} = row("personalization", "open_loops_enabled")
      assert {:ok, on} = ConfigStore.load_runtime_config()
      assert on[:fermix_core][:open_loops] == []
    end

    # MGMT-1 shaping. A value that names something is one line: the line break a
    # paste carries at its end is trimmed, and one left inside is refused before
    # anything is written.
    test "an identifier value takes one trimmed line and refuses a control character inside" do
      assert {:ok, _result} =
               Settings.apply("meetings", %{"meetings_zoom_account_id" => "acct-1\n"})

      assert %{"value" => "acct-1"} = row("meetings", "meetings_zoom_account_id")

      for {section, key, value} <- [
            {"meetings", "meetings_zoom_account_id", "acct-1\n[fermix_core.providers.anthropic]"},
            {"providers.anthropic", "default_model", "claude\topus"},
            {"computer_history", "computer_history_apps", ["com.apple.Safari\n[sandbox]"]}
          ] do
        assert {:error, {:invalid_params, ^key, sentence}} =
                 Settings.apply(section, %{key => value})

        assert sentence == "This setting takes a single line of text."
      end

      assert %{"value" => "acct-1"} = row("meetings", "meetings_zoom_account_id")
    end

    # The two rows that are prose keep their lines, and the settings file carries
    # them back exactly as they were sent.
    test "the announcement and the communication style keep their line breaks" do
      announcement = "Hello team.\nI take notes for Ana, and \"nothing\" else."
      style = "Terse.\n\tNo preamble."

      assert {:ok, _result} =
               Settings.apply("meetings", %{"meetings_announce_message" => announcement})

      assert {:ok, _result} =
               Settings.apply("personalization", %{"communication_style" => style})

      assert {:ok, persisted} = ConfigStore.load_runtime_config()
      assert persisted[:fermix_core][:meetings][:announce_message] == announcement
      assert persisted[:fermix_core][:personalization][:communication_style] == style
    end

    test "an unknown section is refused" do
      assert Settings.apply("nonesuch", %{}) == {:error, {:unknown_section, "nonesuch"}}
    end
  end

  describe "the external-change refusal" do
    # The outside write lands before the first read of this case on purpose: the
    # state is cached for a second by design, so a case that read it, wrote the
    # file and read again would be asserting on the cache window rather than on
    # the refusal.
    test "a write refuses while an outside edit stands, and lands after a reload", %{home: home} do
      File.write!(Path.join(home, "config.toml"), """
      [fermix_core.memory]
      review_interval_hours = 12
      """)

      assert {:error, {:external_change, ["memory"]}} =
               Settings.apply("memory", %{"review_interval_hours" => 8})

      assert {:ok, reload} = Settings.reload()
      assert reload["reloaded"]
      assert reload["config_state"] == "clear"
      assert Application.get_env(:fermix_core, :memory)[:review_interval_hours] == 12

      assert {:ok, _applied} = Settings.apply("memory", %{"review_interval_hours" => 8})
      assert Application.get_env(:fermix_core, :memory)[:review_interval_hours] == 8
    end

    # A fresh install and a home this daemon wrote are both clear, so the very
    # first write of a new install is never refused.
    test "a home with no settings file lets the first write through" do
      assert {:ok, _applied} = Settings.apply("memory", %{"review_interval_hours" => 6})
      assert Application.get_env(:fermix_core, :memory)[:review_interval_hours] == 6
    end

    test "a file that cannot be read refuses with the parser's own sentence", %{home: home} do
      File.write!(Path.join(home, "config.toml"), "[fermix_core.providers]\nopenai = 5\n")

      assert {:error, {:config_unreadable, sentence}} =
               Settings.apply("memory", %{"review_interval_hours" => 8})

      assert is_binary(sentence) and sentence != ""
      assert {:error, {:config_unreadable, _same}} = Settings.reload()
    end
  end

  # M97 §4: this computer's own settings are read from machine.toml alone, and
  # the outside-edit check compares both files joined, so a section written
  # into config.toml by hand changes nothing it sees. A reload names it once,
  # with where it belongs, and machine.toml still wins.
  describe "a machine setting written into config.toml" do
    test "a reload names it and where it belongs, and reads the machine file's", %{home: home} do
      File.write!(Path.join(home, "machine.toml"), "[sandbox]\nmode = \"strict\"\n")

      File.write!(Path.join(home, "config.toml"), """
      [sandbox]
      mode = "open"

      [fermix_core.computer_use]
      enabled = true
      """)

      log = capture_log(fn -> assert {:ok, %{"reloaded" => true}} = Settings.reload() end)

      assert log =~
               "settings reload: config.toml holds this computer's own settings, which Fermix " <>
                 "reads only from machine.toml, so they are ignored: sandbox, " <>
                 "fermix_core.computer_use."

      assert SandboxConfig.normalize(Application.get_env(:fermix_core, :sandbox)).mode == :strict
      assert Application.get_env(:fermix_core, :computer_use)[:enabled] != true
    end

    test "a reload of a config.toml that holds none says nothing of it", %{home: home} do
      File.write!(
        Path.join(home, "config.toml"),
        "[fermix_core.memory]\nreview_interval_hours = 9\n"
      )

      log = capture_log(fn -> assert {:ok, %{"reloaded" => true}} = Settings.reload() end)

      refute log =~ "this computer's own settings"
    end
  end

  # M54 §12. The account is not asked: the helper derives it when the
  # recipients are confirmed. The guests are a list, and saving any row never
  # turns the channel on: only its own switch does (M53 APP-5, from this
  # channel's first release).
  describe "the iMessage section" do
    test "exists on a Mac and nowhere else" do
      assert %{id: "channels.imessage", pane: "channels", title: "iMessage"} in Settings.sections(
               macos?: true
             )

      refute Enum.any?(Settings.sections(macos?: false), &(&1.id == "channels.imessage"))

      assert Settings.get("channels.imessage", macos?: false) ==
               {:error, {:unknown_section, "channels.imessage"}}

      assert {:error, {:unknown_section, "channels.imessage"}} =
               Settings.apply("channels.imessage", %{"imessage_enabled" => true}, macos?: false)
    end

    test "publishes the owner, the guests and the switch, and no account choice" do
      Application.put_env(:fermix_channels, :imessage, enabled: false)

      assert Enum.map(rows("channels.imessage"), &{&1["key"], &1["kind"], &1["value"]}) == [
               {"imessage_owner_user_id", "text", ""},
               {"imessage_allowed_sender_ids", "list", []},
               {"imessage_enabled", "toggle", false}
             ]

      assert %{
               "label" => "Your Apple ID or phone number",
               "footer" => "The address your iPhone sends iMessages from."
             } = row("channels.imessage", "imessage_owner_user_id")

      assert %{"label" => "Guests", "footer" => "Others who may message Fermix here."} =
               row("channels.imessage", "imessage_allowed_sender_ids")

      assert Enum.all?(rows("channels.imessage"), & &1["restart"])
    end

    test "saved guests read back as their handles" do
      Application.put_env(:fermix_channels, :imessage,
        owner_user_id: "+15551234567",
        allowed_sender_ids: ["friend@example.com"]
      )

      assert %{"value" => "+15551234567"} = row("channels.imessage", "imessage_owner_user_id")

      assert %{"value" => ["friend@example.com"]} =
               row("channels.imessage", "imessage_allowed_sender_ids")
    end

    test "an account choice is no setting of the section" do
      assert {:error, {:invalid_params, "imessage_posture", _sentence}} =
               Settings.apply("channels.imessage", %{"imessage_posture" => "dedicated_account"},
                 macos?: true
               )
    end

    test "saving the owner and the guests never switches the channel on" do
      Application.put_env(:fermix_channels, :imessage, enabled: false)

      assert {:ok, _applied} =
               Settings.apply(
                 "channels.imessage",
                 %{
                   "imessage_owner_user_id" => "+1 555 123 4567",
                   "imessage_allowed_sender_ids" => ["Friend@Example.com"]
                 },
                 macos?: true
               )

      section = Application.get_env(:fermix_channels, :imessage)
      assert section[:enabled] == false
      refute Keyword.has_key?(section, :posture)
      assert section[:owner_user_id] == "+15551234567"
      assert section[:allowed_sender_ids] == ["friend@example.com"]
      refute Keyword.has_key?(section, :mode)
    end
  end

  # The phone channel is a section of its own, not an inventory channel: it has
  # no credential, and its rows are a switch, a port and an address. The switch
  # is applied the moment it is written (M51 §5.5); the rest is read at boot.
  describe "the phone section" do
    test "publishes the live switches and three boot-bound rows with the shipped defaults" do
      Application.delete_env(:fermix_channels, :mobile)

      assert %{id: "channels.mobile", pane: "channels", title: "Phone"} in Settings.sections()

      rows = rows("channels.mobile")

      assert Enum.map(rows, &{&1["key"], &1["kind"], &1["value"]}) == [
               {"mobile_enabled", "toggle", false},
               {"mobile_iroh", "toggle", true},
               {"mobile_port", "number", 4031},
               {"mobile_bind", "text", "0.0.0.0"},
               {"mobile_advertise_mdns", "toggle", false}
             ]

      assert Enum.map(rows, &{&1["key"], &1["restart"]}) == [
               {"mobile_enabled", false},
               {"mobile_iroh", false},
               {"mobile_port", true},
               {"mobile_bind", true},
               {"mobile_advertise_mdns", true}
             ]

      refute Enum.any?(rows, & &1["read_only"])

      # The network rows are for the few who need them; the switches are not.
      assert Enum.map(rows, &{&1["key"], &1["advanced"]}) == [
               {"mobile_enabled", false},
               {"mobile_iroh", false},
               {"mobile_port", true},
               {"mobile_bind", true},
               {"mobile_advertise_mdns", true}
             ]

      # Each footer the Mac's Phone sheet draws is one line there, in a column
      # of about 55 characters; the longer story is the switch's `info`. The
      # channel's own switch is drawn on the Channels row, not in the sheet.
      for %{"key" => key, "footer" => footer} <- rows,
          key != "mobile_enabled",
          do: assert(String.length(footer) <= 55, "#{key}'s footer wraps: #{footer}")

      assert row("channels.mobile", "mobile_iroh")["info"] =~
               "Off keeps your phone to the same network as this Fermix, or Tailscale. " <>
                 "Computers linked to this Fermix stay connected either way."

      # The phone channel runs on Linux too, so none of its rows names the Mac.
      for %{"key" => key} = row <- rows,
          text <- [row["footer"], row["info"]],
          is_binary(text),
          do: refute(text =~ "Mac", "#{key} names the Mac: #{text}")

      assert %{"min" => 1024, "max" => 65_535, "step" => 1, "format" => "integer", "unit" => nil} =
               row("channels.mobile", "mobile_port")
    end

    test "each row reads its own key of the block" do
      Application.put_env(:fermix_channels, :mobile,
        enabled: true,
        iroh: false,
        port: 4040,
        bind: "127.0.0.1",
        advertise_mdns: false
      )

      values = Enum.map(rows("channels.mobile"), &{&1["key"], &1["value"]})

      assert values == [
               {"mobile_enabled", true},
               {"mobile_iroh", false},
               {"mobile_port", 4040},
               {"mobile_bind", "127.0.0.1"},
               {"mobile_advertise_mdns", false}
             ]
    end

    test "each key is written and reads back" do
      writes = [
        {"mobile_enabled", true, :enabled},
        {"mobile_iroh", false, :iroh},
        {"mobile_port", 4040, :port},
        {"mobile_bind", "127.0.0.1", :bind},
        {"mobile_advertise_mdns", false, :advertise_mdns}
      ]

      for {key, value, config_key} <- writes do
        assert {:ok, result} =
                 Settings.apply("channels.mobile", %{key => value},
                   mobile_switch: &switched/1,
                   mobile_reach_switch: &reach_switched/1
                 )

        assert result["applied"] == [key]

        assert Application.get_env(:fermix_channels, :mobile)[config_key] == value
        assert row("channels.mobile", key)["value"] == value
      end
    end

    test "a port outside the range, or not a whole number, is refused in the daemon's words" do
      for port <- [80, 70_000, 4031.5] do
        assert {:error, {:invalid_params, "mobile_port", sentence}} =
                 Settings.apply("channels.mobile", %{"mobile_port" => port})

        assert sentence == "Port must be a whole number between 1024 and 65535."
      end
    end

    # Strict parsing: "0.0.0" is an address only to the lenient short-form
    # reader, and it would bind one the operator never wrote.
    test "an address that is not an IP literal is refused in the daemon's words" do
      for bind <- ["localhost", "0.0.0", ""] do
        assert {:error, {:invalid_params, "mobile_bind", sentence}} =
                 Settings.apply("channels.mobile", %{"mobile_bind" => bind})

        assert sentence == "Listen on must be an IP address, such as `0.0.0.0`."
      end
    end

    test "a refused value leaves the block as it was" do
      Application.put_env(:fermix_channels, :mobile, enabled: false, port: 4031)

      assert {:error, _refusal} =
               Settings.apply(
                 "channels.mobile",
                 %{"mobile_enabled" => true, "mobile_port" => 80},
                 mobile_switch: &switched/1
               )

      assert Application.get_env(:fermix_channels, :mobile) == [enabled: false, port: 4031]
      refute_received {:mobile_switch, _on?}
    end

    test "turning the switch on or off applies it at once" do
      Application.put_env(:fermix_channels, :mobile, enabled: false, port: 4031)

      assert {:ok, on} =
               Settings.apply("channels.mobile", %{"mobile_enabled" => true},
                 mobile_switch: &switched/1
               )

      assert_received {:mobile_switch, true}
      assert on["side_effects"] == []

      assert {:ok, _off} =
               Settings.apply("channels.mobile", %{"mobile_enabled" => false},
                 mobile_switch: &switched/1
               )

      assert_received {:mobile_switch, false}
    end

    test "a write that leaves the switch where it was does not touch it" do
      Application.put_env(:fermix_channels, :mobile, enabled: true, port: 4031)

      assert {:ok, _result} =
               Settings.apply(
                 "channels.mobile",
                 %{"mobile_enabled" => true, "mobile_port" => 4040},
                 mobile_switch: &switched/1
               )

      refute_received {:mobile_switch, _on?}
    end

    test "a switch the channel did not follow is said as a side effect" do
      Application.put_env(:fermix_channels, :mobile, enabled: false, port: 4031)
      sentence = "The phone channel is on but could not start. See the daemon log."

      assert {:ok, result} =
               Settings.apply("channels.mobile", %{"mobile_enabled" => true},
                 mobile_switch: fn true -> {:error, sentence} end
               )

      assert result["side_effects"] == [sentence]
      assert Application.get_env(:fermix_channels, :mobile)[:enabled] == true
    end

    # Reach from anywhere is live within a running phone channel (M62 D4).
    test "moving reach while the phone channel is on applies it at once" do
      Application.put_env(:fermix_channels, :mobile, enabled: true, port: 4031)

      assert {:ok, off} =
               Settings.apply("channels.mobile", %{"mobile_iroh" => false},
                 mobile_reach_switch: &reach_switched/1
               )

      assert_received {:reach_switch, false}
      assert off["side_effects"] == []

      assert {:ok, _on} =
               Settings.apply("channels.mobile", %{"mobile_iroh" => true},
                 mobile_reach_switch: &reach_switched/1
               )

      assert_received {:reach_switch, true}
    end

    # A channel that is off has no reach to switch, and turning the channel on
    # or off carries its reach with it: only the phone switch is called.
    test "reach is not switched on its own while the channel is off or moving" do
      Application.put_env(:fermix_channels, :mobile, enabled: false, port: 4031)

      assert {:ok, _result} =
               Settings.apply("channels.mobile", %{"mobile_iroh" => false},
                 mobile_reach_switch: &reach_switched/1
               )

      assert {:ok, _result} =
               Settings.apply(
                 "channels.mobile",
                 %{"mobile_enabled" => true, "mobile_iroh" => true},
                 mobile_switch: &switched/1,
                 mobile_reach_switch: &reach_switched/1
               )

      assert_received {:mobile_switch, true}
      refute_received {:reach_switch, _on?}
    end

    test "a reach switch the rail did not follow is said as a side effect" do
      Application.put_env(:fermix_channels, :mobile, enabled: true, port: 4031)
      sentence = "Reach from anywhere is on but could not start. See the daemon log."

      assert {:ok, result} =
               Settings.apply("channels.mobile", %{"mobile_iroh" => false},
                 mobile_reach_switch: fn false -> {:error, sentence} end
               )

      assert result["side_effects"] == [sentence]
      assert Application.get_env(:fermix_channels, :mobile)[:iroh] == false
    end

    # A reload is the other way the switch reaches the running config, and it
    # asks for no restart either, so it must apply the switch too.
    test "a reload that moves the switch applies it", %{home: home} do
      Application.put_env(:fermix_channels, :mobile, enabled: false, port: 4031)

      assert {:ok, _result} =
               Settings.apply("channels.mobile", %{"mobile_port" => 4040},
                 mobile_switch: &switched/1
               )

      # Only the phone table's switch: the file also carries other channels'
      # `enabled = false`, and turning on a Mac-only one fails the reload off a Mac.
      path = Path.join(home, "config.toml")
      phone_off = ~r/(\[fermix_channels\.mobile\][^\[]*?)enabled = false/

      File.write!(path, Regex.replace(phone_off, File.read!(path), "\\1enabled = true"))
      assert File.read!(path) =~ ~r/\[fermix_channels\.mobile\][^\[]*?enabled = true/
      refute File.read!(path) =~ ~r/\[fermix_channels\.imessage\][^\[]*?enabled = true/

      assert {:ok, reload} = Settings.reload(mobile_switch: &switched/1)
      assert reload["reloaded"]
      assert_received {:mobile_switch, true}
      assert Application.get_env(:fermix_channels, :mobile)[:enabled] == true
    end

    # The block carries keys no pane writes. A write that replaced it instead of
    # merging into it would silently drop the push credentials an operator set.
    test "a write keeps the keys this section does not publish", %{home: home} do
      push = [enabled: true, team_id: "TEAM123456", key_id: "KEY1234567", topic: "ai.fermix.app"]

      Application.put_env(:fermix_channels, :mobile,
        enabled: false,
        mode: :listener,
        streaming: "block",
        push: push
      )

      assert {:ok, _result} =
               Settings.apply("channels.mobile", %{"mobile_enabled" => true},
                 mobile_switch: &switched/1
               )

      mobile = Application.get_env(:fermix_channels, :mobile)
      assert mobile[:enabled] == true
      assert Enum.sort(mobile[:push]) == Enum.sort(push)
      assert mobile[:streaming] == "block"
      assert File.read!(Path.join(home, "config.toml")) =~ "[fermix_channels.mobile.push]"
    end
  end

  # The managed task browser's pane. Its first row is the launcher's answer,
  # injected here so the host's own Chrome never decides a verdict; the other
  # three are the `[fermix_core.browser]` keys a person sets.
  # M91 E3: `[fermix_channels.accessories] enabled`, the StackChan switch. A
  # Mac's only, live like the phone's, and round-tripped through the file.
  describe "the accessories section" do
    test "a Mac publishes one live switch, off by default; another computer has no section" do
      Application.delete_env(:fermix_channels, :accessories)

      assert %{id: "accessories", pane: "voice", title: "StackChan"} in Settings.sections(
               macos?: true
             )

      refute Enum.any?(Settings.sections(macos?: false), &(&1.id == "accessories"))
      refute Settings.section?("accessories", macos?: false)

      assert [row] = rows("accessories")

      assert {row["key"], row["kind"], row["value"], row["restart"]} ==
               {"accessories_enabled", "toggle", false, false}

      assert row["label"] == "Allow a StackChan connection"
      assert Copy.violations(row["footer"], :prose) == []
    end

    test "turning it on writes the file, applies at once and needs no restart", %{home: home} do
      Application.delete_env(:fermix_channels, :accessories)

      assert {:ok, result} =
               Settings.apply("accessories", %{"accessories_enabled" => true},
                 macos?: true,
                 accessories_switch: &accessories_switched/1
               )

      assert_received {:accessories_switch, true}
      assert result["applied"] == ["accessories_enabled"]
      assert result["side_effects"] == []
      refute RestartState.boot_bound?([:channels, :accessories, :enabled])
      assert Application.get_env(:fermix_channels, :accessories) == [enabled: true]
      assert row("accessories", "accessories_enabled")["value"] == true

      # The save reads back as it was written: the section, then its one key,
      # in this computer's own file (M97 §4).
      text = File.read!(Path.join(home, "machine.toml"))
      assert text =~ "[fermix_channels.accessories]"
      assert {:ok, persisted} = RestartState.load_persisted()
      assert persisted.fermix_channels[:accessories] == [enabled: true]

      assert {:ok, _off} =
               Settings.apply("accessories", %{"accessories_enabled" => false},
                 macos?: true,
                 accessories_switch: &accessories_switched/1
               )

      assert_received {:accessories_switch, false}
      assert Application.get_env(:fermix_channels, :accessories) == []
    end

    test "a switch the link did not follow is said as a side effect" do
      Application.delete_env(:fermix_channels, :accessories)
      sentence = "StackChan is on but could not start. See the daemon log."

      assert {:ok, result} =
               Settings.apply("accessories", %{"accessories_enabled" => true},
                 macos?: true,
                 accessories_switch: fn true -> {:error, sentence} end
               )

      assert result["side_effects"] == [sentence]
    end

    test "a value that is not a switch is refused by name" do
      assert {:error, {:invalid_params, "accessories_enabled", _sentence}} =
               Settings.apply("accessories", %{"accessories_enabled" => "yes please"},
                 macos?: true,
                 accessories_switch: &accessories_switched/1
               )

      refute_received {:accessories_switch, _on?}
    end
  end

  describe "the browser section" do
    test "publishes the browser in force and three live settings with their defaults" do
      Application.delete_env(:fermix_core, :browser)

      assert %{id: "browser", pane: "browser", title: "Browser"} in Settings.sections()

      rows = rows("browser")

      assert Enum.map(rows, &{&1["key"], &1["kind"]}) == [
               {"browser_executable", "text"},
               {"browser_default_profile", "choice"},
               {"browser_max_tabs", "number"},
               {"browser_allowed_hosts", "list"}
             ]

      refute Row.restart?(:browser)
      assert Enum.all?(rows, &(&1["restart"] == false))
      assert row("browser", "browser_executable")["read_only"] == true

      assert row("browser", "browser_default_profile")["value"] == "fermix"

      assert option_values("browser", "browser_default_profile") ==
               ~w(fermix fermix_headless fermix_visible)

      assert %{"value" => 10, "min" => 1, "max" => nil, "step" => 1, "format" => "integer"} =
               row("browser", "browser_max_tabs")

      assert row("browser", "browser_allowed_hosts")["value"] == ["localhost", "127.0.0.1", "::1"]
    end

    test "the browser in force is a name, and no browser is a sentence" do
      found = fn _block -> {:ok, %{path: "/Applications/x", label: "Google Chrome"}} end

      missing = fn _block ->
        {:error, BrowserError.new("chrome_missing", "Chrome executable was not found")}
      end

      assert %{"value" => "Google Chrome", "footer" => nil} = executable_row(found)

      assert %{"value" => nil, "footer" => "No Chrome or Chromium is installed."} =
               executable_row(missing)
    end

    # A download does not clear a configuration the launcher refuses, so the row
    # says what the launcher would say. The default resolver reads the section's
    # own snapshot, not the host, which is what makes this case hermetic: the
    # refusal comes before any browser is looked for.
    test "a browser configuration the launcher refuses is named in its own words" do
      snapshot = %{fermix_core: [browser: [default_profile: "selected_tab"]]}
      [executable | _rest] = Browser.rows("browser", snapshot)

      assert executable["value"] == nil

      assert executable["footer"] ==
               ~s(default_profile "selected_tab" is not a browser profile tasks can run in)
    end

    test "each key is written, reads back, and asks for no restart", %{home: home} do
      writes = [
        {"browser_default_profile", "fermix_headless", :default_profile},
        {"browser_max_tabs", 4, :max_tabs},
        {"browser_allowed_hosts", ["nas.local", "192.168.1.20"], :allowed_hosts}
      ]

      for {key, value, config_key} <- writes do
        assert {:ok, result} = Settings.apply("browser", %{key => value})

        assert result["applied"] == [key]
        refute Enum.any?(result["restart"]["reasons"], &(&1["section"] == "browser"))
        assert Application.get_env(:fermix_core, :browser)[config_key] == value
        assert row("browser", key)["value"] == value
      end

      # This machine's own (M97 D28d): the keys are in its machine file.
      contents = File.read!(Path.join(home, "machine.toml"))
      assert contents =~ ~s(default_profile = "fermix_headless")
      assert contents =~ "max_tabs = 4"
      refute File.read!(Path.join(home, "config.toml")) =~ "max_tabs"
    end

    test "a value the browser would refuse at launch is refused in its own words" do
      Application.delete_env(:fermix_core, :browser)

      refusals = [
        {"browser_max_tabs", 0, "max_tabs must be a positive integer"},
        {"browser_max_tabs", 2.5, "max_tabs must be a positive integer"},
        {"browser_allowed_hosts", ["münchen.de"], "is not a canonical host spelling"}
      ]

      for {key, value, sentence} <- refusals do
        assert {:error, {:invalid_params, ^key, refusal}} =
                 Settings.apply("browser", %{key => value})

        assert refusal =~ sentence
      end

      assert Application.get_env(:fermix_core, :browser) == nil
    end

    # `fermix_chrome` is a profile a task names for a page's WebMCP tools, not a
    # way tasks run, so the choice neither publishes nor takes it.
    test "how tasks run takes only the managed profiles it publishes" do
      for profile <- ["selected_tab", "fermix_chrome"] do
        assert {:error, {:invalid_params, "browser_default_profile", sentence}} =
                 Settings.apply("browser", %{"browser_default_profile" => profile})

        assert sentence == "This setting takes one of its published values."
      end
    end

    test "the browser in force is shown here and changed elsewhere" do
      assert {:error, {:invalid_params, "browser_executable", sentence}} =
               Settings.apply("browser", %{"browser_executable" => "Chromium"})

      assert sentence == "This setting is shown here and changed elsewhere."
    end

    # The golden illustrates a write that asks for no restart, but the restart
    # state is the daemon's whole, so a reason another section left standing is
    # not this write's. The reason list is compared by what this write adds.
    test "the browser apply fixture carries the shape the writer returns" do
      assert {:ok, result} =
               Settings.apply("browser", %{"browser_default_profile" => "fermix_headless"})

      golden = named_fixture_result("settings_apply_browser")

      assert golden["restart"] == %{"required" => false, "reasons" => []}
      refute Enum.any?(result["restart"]["reasons"], &(&1["section"] == "browser"))
      assert shape(without_reasons(result)) == shape(without_reasons(golden))
    end
  end

  # The pitfall this exists for: a section that normalizes strings into atoms
  # must render them back in the spelling the parser accepts, or the very next
  # load raises and the daemon cannot boot on the file it just wrote. Seeded
  # with the NORMALIZED application-env shapes, because the live snapshot is
  # what a save actually persists.
  # The store a new secret is written to. On a Linux desktop that logs in with a
  # fingerprint the login keyring stays locked, and before this section the file
  # store could be chosen only from a terminal, so a key saved from the app met
  # an unlock prompt for a password its owner did not know.
  # What an owner reads a secret as, outside its row (the move's review and
  # the Always On summary): the label its row shows, with the section's title
  # where the label alone does not say which.
  describe "the names of secrets" do
    test "each is its row's label, with its section's title when the label does not name it" do
      names = Settings.secret_names()

      assert names["anthropic_api_key"] == "Anthropic key"
      assert names["telegram_bot_token"] == "Bot token in Telegram"
      # No section shows another S3 service's keys (ALWAYS_ON_PANE §3.12), so
      # they are named nowhere and a move's review counts them.
      refute Map.has_key?(names, "snapshot_s3_secret_access_key")

      # The first section that shows a secret names it.
      assert names["openai_api_key"] == "OpenAI key"

      for {id, name} <- names do
        assert Copy.violations(name, :name) == [], "#{id}: #{name}"
        assert Copy.summary_violations(name) == [], "#{id}: #{name}"
      end
    end
  end

  describe "the secrets section" do
    # The suite's compiled telegram token is plaintext, and every save secures a
    # plaintext value into the store in force, the switching save included. The
    # token is dropped so each case observes only the secret it saves itself.
    setup do
      Application.delete_env(:fermix_core, :secret_store)
      Application.put_env(:fermix_channels, :telegram, enabled: false)
      on_exit(fn -> SecretWriterStub.clear_verdict(:keyring) end)
    end

    test "publishes one closed choice between the two stores, the keyring by default" do
      assert %{id: "secrets", pane: "secrets", title: "Secrets"} in Settings.sections()

      assert [row] = rows("secrets")

      assert %{
               "key" => "secret_store",
               "kind" => "choice",
               "label" => "Keep secrets in",
               "value" => "keyring",
               "suggestions" => false,
               "read_only" => false
             } = row

      assert Enum.map(row["options"], &{&1["value"], &1["label"], &1["disabled"]}) == [
               {"keyring", "Your keyring", false},
               {"file", "A private file", false}
             ]

      assert row["footer"] =~ "Fermix home"
      assert row["info"] =~ "Secrets you already saved stay where they are until you enter each"
      refute row["info"] =~ "fermix setup"
    end

    # `config_store.ex` applies the store on every save, so the flag the row
    # derives says no restart, and the restart state after a switch agrees.
    test "the row asks for no restart, because the store is applied live" do
      assert %{"restart" => false} = row("secrets", "secret_store")
      assert Row.restart?(:secret_store) == false
    end

    test "reads the store in force" do
      Application.put_env(:fermix_core, :secret_store, :file)

      assert %{"value" => "file"} = row("secrets", "secret_store")
    end

    test "choosing the file store takes effect at once, and the next secret lands in it", %{
      home: home
    } do
      lock_keyring()

      assert {:error, {:secret_store_failed, "telegram_bot_token", "locked"}} =
               Secrets.set("telegram_bot_token", "1:abc")

      assert {:ok, result} = Settings.apply("secrets", %{"secret_store" => "file"})

      assert result["applied"] == ["secret_store"]
      assert result["side_effects"] == []
      refute Enum.any?(result["restart"]["reasons"], &(&1["section"] == "secret_store"))
      assert Application.get_env(:fermix_core, :secret_store) == :file
      assert settings_file(home) =~ ~s(secret_store = "file")
      assert %{"value" => "file"} = row("secrets", "secret_store")

      assert {:ok, %{"present" => true}} = Secrets.set("telegram_bot_token", "1:abc")

      assert SecretWriterStub.get(:telegram_bot_token, store: :file) == {:ok, "1:abc"}
      assert settings_file(home) =~ ~s(bot_token = "#{SecretWriter.file_sentinel()}")
      SecretWriterStub.clear_verdict(:keyring)

      assert SecretWriterStub.get(:telegram_bot_token, store: :keyring) ==
               {:error, :missing_secret}
    end

    test "choosing the keyring again switches back", %{home: home} do
      assert {:ok, _file} = Settings.apply("secrets", %{"secret_store" => "file"})
      assert {:ok, result} = Settings.apply("secrets", %{"secret_store" => "keyring"})

      assert result["applied"] == ["secret_store"]
      assert Application.get_env(:fermix_core, :secret_store) == :keyring
      refute settings_file(home) =~ "secret_store"
      assert %{"value" => "keyring"} = row("secrets", "secret_store")

      assert {:ok, %{"present" => true}} = Secrets.set("telegram_bot_token", "1:abc")

      assert SecretWriterStub.get(:telegram_bot_token, store: :keyring) == {:ok, "1:abc"}
      assert SecretWriterStub.get(:telegram_bot_token, store: :file) == {:error, :missing_secret}
      assert settings_file(home) =~ ~s(bot_token = "#{SecretWriter.sentinel()}")
    end

    test "a secret already saved stays in the store it was saved to", %{home: home} do
      assert {:ok, _stored} = Secrets.set("telegram_bot_token", "1:abc")
      assert {:ok, _file} = Settings.apply("secrets", %{"secret_store" => "file"})

      assert settings_file(home) =~ ~s(bot_token = "#{SecretWriter.sentinel()}")
      assert SecretWriterStub.get(:telegram_bot_token, store: :keyring) == {:ok, "1:abc"}
      assert SecretWriterStub.get(:telegram_bot_token, store: :file) == {:error, :missing_secret}
    end

    test "a store that is not one of the two is refused, and nothing changes", %{home: home} do
      for value <- ["vault", "Keyring", ""] do
        assert {:error, {:invalid_params, "secret_store", sentence}} =
                 Settings.apply("secrets", %{"secret_store" => value})

        assert sentence == "This setting takes one of its published values."
      end

      assert Application.get_env(:fermix_core, :secret_store) == nil
      refute File.exists?(Path.join(home, "config.toml"))
    end

    # The refusal as the app meets it: the field and the sentence ride
    # `details`, so the pane can put the sentence under the control.
    test "the wire refusal names the row and says why" do
      request = %{
        request_id: "req-1",
        protocol_version: 2,
        method: "settings.apply",
        params: %{"section" => "secrets", "values" => %{"secret_store" => "vault"}}
      }

      assert Router.route(request) ==
               {:error, :invalid_params,
                %{
                  "field" => "secret_store",
                  "sentence" => "This setting takes one of its published values."
                }}
    end
  end

  # A cancelled unlock prompt, the way `secret.set` met the owner's keyring.
  defp lock_keyring do
    SecretWriterStub.set_verdict(%{
      store: :keyring,
      state: :locked,
      sentence: "the login keyring is locked"
    })
  end

  defp settings_file(home), do: File.read!(Path.join(home, "config.toml"))

  # M75: Slack takes events by webhook (the default) or over Socket Mode, and
  # each way needs its own credential beside the bot token.
  describe "the Slack section" do
    test "offers the webhook and Socket Mode, the webhook until one is chosen" do
      Application.put_env(:fermix_channels, :slack, [])

      assert %{"kind" => "choice", "value" => "webhook", "restart" => true} =
               row("channels.slack", "slack_mode")

      assert option_values("channels.slack", "slack_mode") == ["webhook", "socket"]
      assert %{"kind" => "secret", "present" => false} = row("channels.slack", "slack_app_token")
    end

    test "choosing Socket Mode writes the mode and leaves the switch alone", %{home: home} do
      Application.put_env(:fermix_channels, :slack, enabled: false, mode: :webhook)

      assert {:ok, result} = Settings.apply("channels.slack", %{"slack_mode" => "socket"})

      assert result["applied"] == ["slack_mode"]
      assert settings_file(home) =~ ~s(mode = "socket")
      assert Keyword.get(Application.get_env(:fermix_channels, :slack), :mode) == :socket
      assert Keyword.get(Application.get_env(:fermix_channels, :slack), :enabled) == false
      assert %{"value" => "socket"} = row("channels.slack", "slack_mode")

      assert {:error, {:invalid_params, "slack_mode", _sentence}} =
               Settings.apply("channels.slack", %{"slack_mode" => "rtm"})
    end

    test "the app-level token is stored like the bot token, as a reference in the file", %{
      home: home
    } do
      assert {:ok, %{"present" => true}} =
               Secrets.set("slack_app_token", "xapp-1-A0TEST-1-c0ffee")

      assert SecretWriterStub.get(:slack_app_token, store: :keyring) ==
               {:ok, "xapp-1-A0TEST-1-c0ffee"}

      assert settings_file(home) =~ ~s(app_token = "#{SecretWriter.sentinel()}")
      refute settings_file(home) =~ "xapp-1-A0TEST"
      assert %{"present" => true} = row("channels.slack", "slack_app_token")
    end
  end

  # M97 §4, §8.2: the computer_history section is this machine's (whether it
  # records, which apps, whether it makes its own notes). The home's route
  # and grants stay in config.toml, with no row, so a write here never
  # reaches them; and the switch's footer says what is true on this machine.
  describe "computer history, this machine's section" do
    test "a Mac with no server names the provider, and no server", %{home: home} do
      footer = history_footer([summarizer: "anthropic"], home, on_server?: false)

      assert footer =~ "summarized by Anthropic, and Fermix keeps the summary."
      assert footer =~ "for 48 hours"
      refute footer =~ "server"
      refute footer =~ "all your computers"
    end

    test "a home with Always On in use says the sitting goes to the server", %{home: home} do
      footer = history_footer([summarizer: "anthropic"], home, on_server?: true)

      assert footer =~ "each finished sitting is sent to your Fermix server"
      assert footer =~ "Summaries from all your computers can be recalled in chat."
      refute footer =~ "Anthropic"
    end

    test "the summarizer row reads this machine's summarizer in force", %{home: home} do
      assert summarizer_value([machine_summarizer: "local", summarizer: "default"], home) ==
               "local"

      assert summarizer_value([summarizer: "default"], home) == "default_provider"
      assert summarizer_value([], home) == "default_provider"
    end

    # M97 §4: the machine file's local summarizer decides over a different one
    # in config.toml, and the row says so; where both agree, nothing is said.
    test "the summarizer row says when this Mac's machine file decides over config.toml", %{
      home: home
    } do
      shadowed = summarizer_row([machine_summarizer: "local", summarizer: "anthropic"], home)
      assert shadowed["value"] == "local"

      assert shadowed["footer"] ==
               ~s(This Mac's `machine.toml` says `summarizer = "local"`, so its notes are made ) <>
                 "here and the summarizer in `config.toml` is not used while that line is there."

      assert summarizer_row([machine_summarizer: "local", summarizer: "local"], home)["footer"] ==
               nil

      assert summarizer_row([machine_summarizer: "local"], home)["footer"] == nil
    end

    test "a write reaches this machine's keys alone, and the home's stay", %{home: home} do
      Application.put_env(:fermix_core, :computer_history,
        enabled: false,
        apps: ["com.example.Notes"],
        summarizer: :anthropic,
        remote_summaries: [:anthropic]
      )

      assert {:ok, _result} =
               Settings.apply("computer_history", %{"computer_history_enabled" => true})

      machine = File.read!(Path.join(home, "machine.toml"))
      config = File.read!(Path.join(home, "config.toml"))

      [_before, own] = String.split(machine, "[fermix_core.computer_history]\n")
      assert own =~ "enabled = true"
      assert own =~ ~s(apps = ["com.example.Notes"])
      refute machine =~ "remote_summaries"
      refute machine =~ "summarizer"
      assert config =~ ~s([fermix_core.computer_history]\nsummarizer = "anthropic")
      assert config =~ ~s(remote_summaries = ["anthropic"])
      refute config =~ "com.example.Notes"
    end
  end

  defp history_rows(block, home, promise) do
    snapshot = %{fermix_core: [computer_history: block]}
    promise = [home: home, os: :macos] ++ promise

    assert {:ok, %{"rows" => rows}} =
             Settings.get("computer_history", snapshot: snapshot, promise: promise)

    rows
  end

  defp history_footer(block, home, promise) do
    rows = history_rows(block, home, promise)
    Enum.find(rows, &(&1["key"] == "computer_history_enabled"))["footer"]
  end

  defp summarizer_value(block, home), do: summarizer_row(block, home)["value"]

  defp summarizer_row(block, home) do
    rows = history_rows(block, home, on_server?: false)
    Enum.find(rows, &(&1["key"] == "computer_history_summarizer"))
  end

  describe "the save then load round trip" do
    test "every section a write touches survives being written and read back", %{home: home} do
      seed_normalized_app_env()

      # This computer's own settings are written by their own section; a write
      # of another leaves them as the machine file holds them (M97 §4).
      assert {:ok, _result} = Settings.apply("sandbox", %{"sandbox_mode" => "strict"})
      assert {:ok, _result} = Settings.apply("memory", %{"review_interval_hours" => 6})
      assert File.exists?(Path.join(home, "config.toml"))

      assert {:ok, reloaded} = ConfigStore.load_runtime_config()
      core = Map.get(reloaded, :fermix_core, [])

      assert core[:computer_history][:summarizer] == :default_provider
      assert core[:providers][:anthropic][:auth_mode] == :oauth
      assert core[:providers][:anthropic][:reasoning_effort] == :high
      assert core[:providers][:anthropic][:fast] == true
      assert core[:transcription][:backend] == "deepgram"
      assert Map.get(reloaded, :sandbox).mode == :strict
      assert core[:realtime][:voice] == "cedar"
    end

    # M97 §4, §7.2: a write of one section writes exactly the machine tables
    # it changed. The machine file is the truth for every other: a table
    # written to the file alone (`ConfigStore.put_machine_table/3`, as a
    # switch or a history off is) is never written back from what this engine
    # last loaded, and what runs follows the file.
    test "a write of another section never rewrites this computer's settings", %{home: home} do
      Application.put_env(:fermix_core, :computer,
        enabled: true,
        reviewed: true,
        files_and_shell: true
      )

      assert {:ok, _result} = Settings.apply("sandbox", %{"sandbox_mode" => "strict"})

      :ok =
        ConfigStore.put_machine_table(home, "fermix_core.computer", [
          {"enabled", "false"},
          {"reviewed", "true"},
          {"files_and_shell", "true"}
        ])

      Application.put_env(:fermix_core, :sandbox, SandboxConfig.normalize(%{mode: :open}))
      assert {:ok, _result} = Settings.apply("memory", %{"review_interval_hours" => 6})

      assert {:ok, reloaded} = ConfigStore.load_runtime_config()
      assert Keyword.fetch!(reloaded.fermix_core[:computer], :enabled) == false
      assert Map.get(reloaded, :sandbox).mode == :strict
      assert reloaded.fermix_core[:memory][:review_interval_hours] == 6
      assert Keyword.fetch!(Application.get_env(:fermix_core, :computer), :enabled) == false
      assert Application.get_env(:fermix_core, :sandbox).mode == :strict
    end

    # The phone block normalizes its mode to an atom and carries a push table;
    # both have to come back from the file a phone-section write leaves behind.
    test "a phone section write survives being written and read back" do
      Application.put_env(:fermix_channels, :mobile,
        enabled: false,
        mode: :listener,
        port: 4031,
        bind: "127.0.0.1",
        advertise_mdns: false,
        streaming: "draft",
        max_media_bytes: 20_971_520,
        media_store_max_bytes: 2_147_483_648,
        push: [enabled: false, team_id: "TEAM123456", topic: "ai.fermix.app"]
      )

      assert {:ok, _result} =
               Settings.apply("channels.mobile", %{
                 "mobile_port" => 4040,
                 "mobile_enabled" => true
               })

      assert {:ok, reloaded} = ConfigStore.load_runtime_config()
      mobile = reloaded |> Map.get(:fermix_channels, []) |> Keyword.get(:mobile, [])

      assert mobile[:enabled] == true
      assert mobile[:port] == 4040
      assert mobile[:mode] == :listener
      assert mobile[:bind] == "127.0.0.1"
      assert mobile[:advertise_mdns] == false
      assert mobile[:streaming] == "draft"

      assert Enum.sort(mobile[:push]) ==
               Enum.sort(enabled: false, team_id: "TEAM123456", topic: "ai.fermix.app")
    end

    # The Slack mode normalizes to an atom; the live block a save reads holds
    # that atom, and the file must carry it back as the same mode (M75).
    test "a Slack mode write survives being written and read back" do
      Application.put_env(:fermix_channels, :slack,
        enabled: true,
        mode: :socket,
        allowed_user_ids: ["U0OWNER"]
      )

      assert {:ok, _result} = Settings.apply("channels.slack", %{"slack_enabled" => true})
      assert {:ok, reloaded} = ConfigStore.load_runtime_config()
      slack = reloaded |> Map.get(:fermix_channels, []) |> Keyword.get(:slack, [])

      assert slack[:mode] == :socket
      assert slack[:enabled] == true

      assert {:ok, _result} = Settings.apply("channels.slack", %{"slack_mode" => "webhook"})
      assert {:ok, reloaded} = ConfigStore.load_runtime_config()
      assert reloaded |> Map.get(:fermix_channels, []) |> get_in([:slack, :mode]) == :webhook
    end

    test "a second save on top of a loaded file is stable" do
      seed_normalized_app_env()
      assert {:ok, _first} = Settings.apply("memory", %{"review_interval_hours" => 6})
      assert {:ok, loaded} = ConfigStore.load_runtime_config()
      :ok = ConfigStore.apply_snapshot(loaded)
      :ok = RestartState.record_persisted_baseline()

      assert {:ok, _second} = Settings.apply("memory", %{"review_interval_hours" => 7})
      assert {:ok, again} = ConfigStore.load_runtime_config()

      assert Map.get(again, :fermix_core)[:memory][:review_interval_hours] == 7
      assert Map.get(again, :fermix_core)[:computer_history][:summarizer] == :default_provider
    end
  end

  # Live application environment in the shape the normalizers leave it: atoms
  # where a section normalizes to atoms, which is exactly the shape a save reads
  # and the shape a TOML-string fixture would never exercise.
  defp seed_normalized_app_env do
    Application.put_env(:fermix_core, :computer_history,
      enabled: true,
      apps: ["com.apple.Safari"],
      summarizer: :default_provider
    )

    Application.put_env(:fermix_core, :providers,
      anthropic: [
        auth_mode: :oauth,
        reasoning_effort: :high,
        default_model: "claude-opus-5",
        fast: true
      ]
    )

    Application.put_env(:fermix_core, :transcription, backend: "deepgram", model: "nova-3")
    Application.put_env(:fermix_core, :realtime, enabled: true, voice: "cedar")

    Application.put_env(:fermix_core, :sandbox, SandboxConfig.normalize(%{mode: :strict}))
  end

  # M45 §4.4: one row per allowed or stored name, after the allow list. The
  # snapshot is passed in, so each shape is seeded rather than inherited.
  describe "the sandbox environment rows" do
    setup do
      profile = Application.get_env(:fermix_core, :profile)
      Application.delete_env(:fermix_core, :profile)
      on_exit(fn -> restore(:fermix_core, :profile, profile) end)
      :ok
    end

    test "every name state has its own row, in allow-list order then stored names" do
      rows = env_rows(sandbox_with_every_shape())

      assert Enum.map(rows, & &1["key"]) ==
               ~w(env:STORED_KEY env:UNSTORED_KEY env:HELPER_KEY env:ALIAS_KEY env:A_PARKED env:Z_PARKED)

      assert Enum.map(rows, & &1["label"]) ==
               ~w(STORED_KEY UNSTORED_KEY HELPER_KEY ALIAS_KEY A_PARKED Z_PARKED)
    end

    test "a stored and allowed name is a present secret row" do
      row = env_row(sandbox_with_every_shape(), "STORED_KEY")

      assert %{"kind" => "secret", "present" => true, "value" => nil, "footer" => nil} = row
      assert row["read_only"] == false
    end

    test "a stored name that is no longer allowed says it is parked" do
      row = env_row(sandbox_with_every_shape(), "A_PARKED")

      assert %{"kind" => "secret", "present" => true, "value" => nil} = row

      assert row["footer"] ==
               "Stored, but commands do not get it until the name is allowed again."
    end

    test "an allowed name with no source is a secret row that is not stored" do
      row = env_row(sandbox_with_every_shape(), "UNSTORED_KEY")

      assert %{"kind" => "secret", "present" => false, "value" => nil} = row
      assert row["footer"] == "Not stored. Commands get it only if Fermix was started with it."
    end

    test "a helper or an alias is a read-only text row saying where the value comes from" do
      helper = env_row(sandbox_with_every_shape(), "HELPER_KEY")
      alias_row = env_row(sandbox_with_every_shape(), "ALIAS_KEY")

      assert %{"kind" => "text", "read_only" => true, "present" => nil, "value" => nil} = helper
      assert helper["footer"] == "Read by a command set in the settings file."

      assert %{"kind" => "text", "read_only" => true, "value" => "ALPACA_OLD_NAME"} = alias_row

      assert alias_row["footer"] ==
               "Read from another variable in the environment Fermix was started with."
    end

    # Offering Add on a name every store refuses is a control whose save always
    # fails; the row says what is in force instead.
    test "an allowed name Fermix cannot store is read-only" do
      rows = env_rows(sandbox_from(env: [allow: ["HOME", "MY-VAR"]]))

      assert Enum.map(rows, & &1["key"]) == ["env:HOME", "env:MY-VAR"]

      for row <- rows do
        assert %{"kind" => "text", "read_only" => true, "value" => nil} = row

        assert row["footer"] ==
                 "Fermix cannot store a value under this name. " <>
                   "Commands get it from the environment Fermix was started with."
      end
    end

    test "presence comes from the settings file alone, never a keychain read" do
      Application.put_env(:fermix_core, :secret_writer, FermixTestSupport.CountingSecretWriter)
      :ok = FermixTestSupport.CountingSecretWriter.watch()

      rows = env_rows(sandbox_with_every_shape())

      assert Enum.any?(rows, &(&1["present"] == true))
      refute_received {:secret_writer_get, _key}
    end

    test "the allow-list and name rows derive their restart flag from the env rule" do
      {:ok, %{"rows" => rows}} =
        Settings.get("sandbox", snapshot: snapshot_with(sandbox_with_every_shape()))

      live = Row.restart?([:sandbox, :env])

      refute live
      assert live == RestartState.boot_bound?([:sandbox, :env])

      for row <- rows, row["key"] == "sandbox_env_allow" or env_key?(row) do
        assert row["restart"] == live, row["key"]
      end

      for row <- rows, row["key"] in ["sandbox_mode", "sandbox_profile"] do
        assert row["restart"] == Row.restart?(:sandbox)
      end
    end

    test "settings.apply refuses every name row: values cross in secret.set alone" do
      Application.put_env(:fermix_core, :sandbox, sandbox_with_every_shape())

      assert {:error, {:invalid_params, "env:UNSTORED_KEY", sentence}} =
               Settings.apply("sandbox", %{"env:UNSTORED_KEY" => "a-value"})

      assert sentence == "This is a secret. Store it with secret.set instead."

      assert {:error, {:invalid_params, "env:HELPER_KEY", _read_only}} =
               Settings.apply("sandbox", %{"env:HELPER_KEY" => "a-value"})
    end
  end

  # M119 S6b, section 08: the planner model a window task asks when the matcher
  # cannot read a command. The offered list is handed in (`planner_offered:`),
  # except where the build's own list is the subject.
  describe "the planner model row" do
    test "with no planner provider set up, the build's row is None alone" do
      row = build_planner_row([])

      assert row["kind"] == "choice"
      assert row["label"] == "Planner model"
      assert row["value"] == ""
      assert row["restart"] == false
      assert [%{"value" => "", "label" => "None", "disabled" => false}] = row["options"]
      assert is_binary(row["footer"]) and row["footer"] != ""
    end

    test "the build offers each route on its list once its provider is set up" do
      openai = build_planner_row(openai: [api_key: "sk-test"])

      assert Enum.map(openai["options"], &{&1["value"], &1["label"]}) == [
               {"", "None"},
               {"openai_terra_6_1", "OpenAI · GPT-6.1 Terra"}
             ]

      every =
        build_planner_row(
          anthropic: [api_key: "sk-ant-test"],
          openai: [api_key: "sk-test"],
          openrouter: [api_key: "sk-or-test"],
          mistral: [api_key: "mistral-test"],
          vercel: [api_key: "vck-test"]
        )

      assert Enum.map(every["options"], & &1["value"]) == [
               "",
               "anthropic_haiku_5_5",
               "openrouter_haiku_5_5",
               "openai_terra_6_1",
               "openrouter_terra_6_1",
               "openrouter_qwen_4_35b"
             ]
    end

    test "an offered entry is offered once its provider is set up, never before" do
      row =
        planner_row([], [openrouter: [api_key: "sk-or-test"]], [
          :openrouter_qwen_4_35b,
          :mistral_5_flash
        ])

      assert Enum.map(row["options"], &{&1["value"], &1["label"], &1["disabled"]}) == [
               {"", "None", false},
               {"openrouter_qwen_4_35b", "OpenRouter · Qwen 4 35B", false}
             ]
    end

    test "a chosen entry whose provider is no longer set up stays, unavailable with why" do
      row = planner_row([window_planner: "mistral_5_flash"], [], [:mistral_5_flash])

      assert row["value"] == "mistral_5_flash"
      assert [_none, chosen] = row["options"]
      assert chosen["label"] == "Mistral · Mistral 5 Flash"
      assert chosen["disabled"] == true
      assert chosen["hint"] =~ "Mistral"
    end

    test "a chosen entry a release dropped stays, unavailable with why" do
      ready = [vercel: [api_key: "vck-test"]]

      for {id, label} <- [
            {"vercel_qwen_4_35b", "Vercel · Qwen 4 35B"},
            {"retired_entry_9", "`retired_entry_9`"}
          ] do
        row = planner_row([window_planner: id], ready, [])

        assert row["value"] == id
        assert [_none, chosen] = row["options"]
        assert {chosen["value"], chosen["label"], chosen["disabled"]} == {id, label, true}
        assert is_binary(chosen["hint"]) and chosen["hint"] != ""
      end
    end

    test "a write takes None or an entry that can run, and refuses one that cannot", %{
      home: home
    } do
      Application.put_env(:fermix_core, :computer_use, enabled: true)
      offered = [planner_offered: [:mistral_5_flash]]
      key = "computer_use_window_planner"

      # Not set up: not offered, so not a value this row takes.
      assert {:error, {:invalid_params, ^key, _sentence}} =
               Settings.apply("computer_use", %{key => "mistral_5_flash"}, offered)

      refute File.exists?(Path.join(home, "machine.toml"))

      Application.put_env(:fermix_core, :providers, mistral: [api_key: "sk-test"])
      assert {:ok, _result} = Settings.apply("computer_use", %{key => "mistral_5_flash"}, offered)
      assert File.read!(Path.join(home, "machine.toml")) =~ ~s(window_planner = "mistral_5_flash")

      assert Application.get_env(:fermix_core, :computer_use)[:window_planner] ==
               "mistral_5_flash"

      # Its provider gone, the saved entry stays the value and a write of it
      # is refused with the reason the row shows.
      Application.put_env(:fermix_core, :providers, [])

      assert {:error, {:invalid_params, ^key, refused}} =
               Settings.apply("computer_use", %{key => "mistral_5_flash"}, offered)

      assert refused =~ "Mistral"

      assert {:ok, _result} = Settings.apply("computer_use", %{key => ""}, offered)
      refute File.read!(Path.join(home, "machine.toml")) =~ "window_planner"
      assert Application.get_env(:fermix_core, :computer_use)[:enabled] == true
    end
  end

  defp planner_row(block, providers, offered) do
    snapshot = %{fermix_core: [computer_use: block, providers: providers]}

    assert {:ok, %{"rows" => rows}} =
             Settings.get("computer_use", snapshot: snapshot, planner_offered: offered)

    Enum.find(rows, &(&1["key"] == "computer_use_window_planner")) || flunk("no planner row")
  end

  # The row as the build offers it: no `planner_offered:`, so the list is the
  # build's own.
  defp build_planner_row(providers) do
    snapshot = %{fermix_core: [computer_use: [enabled: true], providers: providers]}

    assert {:ok, %{"rows" => rows}} = Settings.get("computer_use", snapshot: snapshot)
    Enum.find(rows, &(&1["key"] == "computer_use_window_planner")) || flunk("no planner row")
  end

  # The golden envelopes are hand-written, and a responder round trip proves only
  # that a map survives being encoded. These drive the real writers and compare
  # key shapes, so renaming a field here fails the export rather than shipping a
  # client that validates against a shape the daemon no longer produces.
  describe "the published contract" do
    # A boot-bound change first, so the restart reason list is populated by this
    # case rather than by whichever case ran before it: an empty list is its own
    # shape, so a fixture illustrating a reason would pass or fail on order.
    test "the apply fixture carries the shape the writer returns" do
      assert {:ok, result} = Settings.apply("realtime", %{"realtime_enabled" => true})

      assert result["restart"]["reasons"] != []
      assert shape(result) == shape(fixture_result("settings.apply"))
    end

    test "the reload fixture carries the shape the reloader returns" do
      assert {:ok, _applied} = Settings.apply("realtime", %{"realtime_enabled" => true})

      assert {:ok, result} = Settings.reload()

      assert result["restart"]["reasons"] != []
      assert shape(result) == shape(fixture_result("settings.reload"))
    end
  end

  defp without_reasons(result), do: update_in(result, ["restart"], &Map.delete(&1, "reasons"))

  defp executable_row(resolve) do
    "browser"
    |> Browser.rows(%{fermix_core: []}, resolve: resolve)
    |> Enum.find(&(&1["key"] == "browser_executable"))
  end

  defp named_fixture_result(name) do
    :fermix_core
    |> Application.app_dir("priv/management/fixtures/success.jsonl")
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
    |> Enum.find(&(&1["name"] == name))
    |> get_in(["response", "result"])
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

  # Keys and container kinds only: values differ between a fixture and a live
  # run by construction, and an empty list is its own shape so a fixture
  # illustrating an element the daemon never returns still fails.
  defp shape(value) when is_map(value), do: Map.new(value, fn {k, v} -> {k, shape(v)} end)
  defp shape([]), do: []
  defp shape([head | _rest]), do: [shape(head)]
  defp shape(_value), do: :scalar

  # Read as on a Mac, so a section that exists only there reads the same on
  # every CI leg; the platform gate itself has its own cases.
  # The phone channel's switch as settings call it, without starting anything.
  defp switched(on?) do
    send(self(), {:mobile_switch, on?})
    :ok
  end

  defp accessories_switched(on?) do
    send(self(), {:accessories_switch, on?})
    :ok
  end

  defp reach_switched(on?) do
    send(self(), {:reach_switch, on?})
    :ok
  end

  defp rows(id) do
    {:ok, %{"rows" => rows}} = Settings.get(id, macos?: true)
    rows
  end

  defp backend_row(section, key, opts) do
    section
    |> Voice.rows(ConfigStore.current_snapshot(), opts)
    |> Enum.find(&(&1["key"] == key))
  end

  defp local_option(section, key, opts) do
    section
    |> backend_row(key, opts)
    |> Map.fetch!("options")
    |> Enum.find(&(&1["value"] == "local"))
  end

  # A machine this build pins a sidecar for, whichever one the suite runs on.
  defp pinned, do: [releases: FermixTestSupport.SttPins.for_this_host()]

  defp put_transcription(config), do: Application.put_env(:fermix_core, :transcription, config)

  defp put_meetings(config), do: Application.put_env(:fermix_core, :meetings, config)

  # Every §4.4 name state at once: stored and allowed, allowed with no source,
  # allowed through a helper, allowed through an alias, and two stored names no
  # longer allowed (published sorted, after the allow list).
  defp sandbox_with_every_shape do
    sandbox_from(
      env: [
        allow: ~w(STORED_KEY UNSTORED_KEY HELPER_KEY ALIAS_KEY),
        sources: %{
          "STORED_KEY" => managed("STORED_KEY"),
          "HELPER_KEY" => %{source: :command, command: "/usr/local/bin/op", args: ["read"]},
          "ALIAS_KEY" => %{source: :env, name: "ALPACA_OLD_NAME"},
          "Z_PARKED" => managed("Z_PARKED"),
          "A_PARKED" => managed("A_PARKED")
        }
      ]
    )
  end

  defp managed(name), do: SecretWriter.command_source({:external_env, name})

  defp sandbox_from(config), do: SandboxConfig.normalize(config)

  defp snapshot_with(sandbox), do: Map.put(ConfigStore.current_snapshot(), :sandbox, sandbox)

  defp env_rows(sandbox) do
    {:ok, %{"rows" => rows}} = Settings.get("sandbox", snapshot: snapshot_with(sandbox))
    Enum.filter(rows, &env_key?/1)
  end

  defp env_row(sandbox, name),
    do: Enum.find(env_rows(sandbox), &(&1["label"] == name)) || flunk("no env row for #{name}")

  defp env_key?(row), do: String.starts_with?(row["key"], "env:")

  defp row(id, key), do: Enum.find(rows(id), &(&1["key"] == key)) || flunk("no #{id}/#{key} row")

  defp option_values(id, key),
    do: id |> row(key) |> Map.fetch!("options") |> Enum.map(& &1["value"])

  defp restore(app, key, nil), do: Application.delete_env(app, key)
  defp restore(app, key, value), do: Application.put_env(app, key, value)

  defp restore_fetched(app, key, :error), do: Application.delete_env(app, key)
  defp restore_fetched(app, key, {:ok, value}), do: Application.put_env(app, key, value)
end
