defmodule FermixCore.Management.Settings.Voice do
  @moduledoc """
  The `realtime`, `transcription`, `dictation` and `meetings` sections (M34
  native setup §5.3, §5.4).

  The voice provider's key is named on the voice section rather than hidden: it
  is the same slot that provider uses (OpenAI's for both OpenAI engines,
  SpaceXAI's for Grok), and a pane that showed a second, unrelated-looking key
  row is what made operators store it twice.

  The voice engine is not a row: it is derived from the model, which is the one
  choice an operator makes. The rows below the model are still scoped to the
  engine in force — each engine ships its own voices, reasoning effort is a
  Realtime-only setting, and under a task engine (Live, Grok) the provider that
  answers is worth naming because it is not the one that speaks. Publishing
  another engine's voices would offer a value `settings.apply` refuses at the
  configuration boundary.

  The pane is long, so a footer here is one short sentence that says what the
  label cannot, and a row whose label says it all has none.
  """

  alias FermixCore.Home.AlwaysOn
  alias FermixCore.Management.Settings.Row
  alias FermixCore.Management.Settings.Source
  alias FermixCore.Meetings
  alias FermixCore.Meetings.Config, as: MeetingsConfig
  alias FermixCore.Providers.Descriptor
  alias FermixCore.Providers.ModelCatalog
  alias FermixCore.Providers.PrimaryConfig
  alias FermixCore.Realtime.Config, as: RealtimeConfig
  alias FermixCore.Transcription.Local, as: LocalTranscription
  alias FermixCore.Transcription.Local.Packs, as: SpeechPacks
  alias FermixCore.Transcription.Registry, as: TranscriptionRegistry

  @sections [
    %{id: "realtime", pane: "voice", title: "Voice"},
    %{id: "transcription", pane: "voice", title: "Voice notes"},
    %{id: "dictation", pane: "voice", title: "Dictation"},
    %{id: "meetings", pane: "meetings", title: "Meeting notetaker"}
  ]

  # The key slot each transcription backend reads. `local` runs on this machine
  # and authenticates with nothing, so it has no row rather than an empty one.
  @backend_secrets %{
    "openai" => :transcription_openai_api_key,
    "xai" => :transcription_xai_api_key,
    "deepgram" => :deepgram_api_key
  }

  # The engines in the order the configuration publishes them, each named by
  # what it does for the operator rather than by its wire word.
  @engine_labels %{
    "openai_realtime" => "Realtime, integrated tools",
    "openai_live" => "Live, with your Fermix agent",
    "xai_realtime" => "Grok, with your Fermix agent"
  }

  # The name a task engine's backend row gives the voice that speaks.
  @speaking_engines %{"openai_live" => "Live", "xai_realtime" => "Grok"}

  @conversation_labels %{
    "chat" => "Yes",
    "private" => "No, keep each call private"
  }

  @effort_labels %{
    "minimal" => "Minimal",
    "low" => "Low",
    "medium" => "Medium",
    "high" => "High",
    "xhigh" => "Extra high"
  }

  @doc """
  The operator-facing name of one voice engine.

  Published because both doors render it: the descriptor carries it to the app
  and the browser setup pane reads it here, so a name fixed in one place is
  fixed in both rather than drifting into two spellings of one engine.
  """
  @spec engine_label(String.t()) :: String.t()
  def engine_label(engine) when is_binary(engine), do: Map.fetch!(@engine_labels, engine)

  @doc "Every section this module owns, in publication order."
  @spec sections() :: [%{id: String.t(), pane: String.t(), title: String.t()}]
  def sections, do: @sections

  @doc "Whether this module owns the named section."
  @spec owns?(String.t()) :: boolean()
  def owns?(section) when is_binary(section), do: Enum.any?(@sections, &(&1.id == section))

  @doc """
  The rows of one owned section.

  `opts` reach `FermixCore.Transcription.Local`, whose `releases:` seam stands
  for the machine's pin, and `FermixCore.Meetings.meet_here/1`, whose
  `:always_on_server` seam stands for whether this is an Always On server,
  which the on-device rows read too. The settings methods pass none.
  """
  @spec rows(String.t(), Source.snapshot(), keyword()) :: [Row.t()]
  def rows(section, snapshot, opts \\ [])

  def rows("realtime", snapshot, _opts) do
    config = RealtimeConfig.normalize(Source.core(snapshot, :realtime))
    restart = Row.restart?(:realtime)

    realtime_switch_rows(config, restart) ++
      realtime_engine_rows(config, snapshot, restart) ++
      [realtime_screen_row(config, restart)] ++
      realtime_key_row(config, snapshot) ++ realtime_budget_rows(config, restart)
  end

  def rows("transcription", snapshot, opts) do
    block = Source.core(snapshot, :transcription)
    backend = Source.string(block, :backend, "openai")
    restart = Row.restart?(:transcription)
    options = backend_options(backend, opts)

    transcription_choice_rows(block, backend, options, restart, opts) ++
      transcription_key_row(snapshot, backend, restart)
  end

  # Dictation's key row is only for a provider of its own: voice notes' is the
  # row above, and one key is never asked for twice. The Speech language is
  # on-device speech's, for voice notes and meetings as well, and is shown
  # wherever on-device speech can be chosen.
  def rows("dictation", snapshot, opts) do
    block = Source.core(snapshot, :transcription)
    voice_notes = Source.string(block, :backend, "openai")
    chosen = Source.string(block, :dictation_backend)
    in_force = if chosen == "", do: voice_notes, else: chosen
    offer = LocalTranscription.offer(in_force, opts)
    restart = Row.restart?(:transcription)
    row = dictation_backend_row(chosen, in_force, offer, restart, opts)

    key_rows =
      if chosen in ["", voice_notes],
        do: [],
        else: transcription_key_row(snapshot, chosen, restart)

    [row | key_rows] ++ speech_language_rows(block, offer, restart, opts)
  end

  def rows("meetings", snapshot, opts) do
    block = Source.core(snapshot, :meetings)
    in_force = Source.string(block, :transcription_backend)
    restart = Row.restart?(:meetings)
    options = backend_options(in_force, opts)

    meetings_bot_rows(block, restart, opts) ++
      meetings_zoom_rows(block, snapshot, restart) ++
      [meetings_backend_row(block, options, restart)]
  end

  defp realtime_switch_rows(config, restart) do
    [
      Row.new("realtime_enabled", :toggle, "Talk to Fermix",
        value: config.enabled?,
        restart: restart
      ),
      Row.new("realtime_model", :choice, "Model",
        footer: "Live and Grok bill by the minute.",
        value: config.model,
        options: Enum.map(RealtimeConfig.all_models(), &model_option/1),
        restart: restart
      ),
      Row.new("realtime_voice", :choice, "Voice",
        value: config.voice,
        options: Enum.map(RealtimeConfig.valid_voices(config.engine), &voice_option/1),
        restart: restart
      )
    ]
  end

  # Reasoning effort is a Realtime session setting with no task-engine
  # equivalent, so under Live or Grok it is not a row with a disabled control:
  # it is not a setting.
  defp realtime_engine_rows(%{engine: "openai_realtime"} = config, _snapshot, restart) do
    [
      Row.new("realtime_reasoning_effort", :choice, "Reasoning effort",
        value: config.reasoning_effort,
        options: Enum.map(RealtimeConfig.valid_reasoning_efforts(), &effort_option/1),
        restart: restart
      )
    ]
  end

  # A task engine speaks; the operator's own primary provider answers. That split
  # is the one thing about these engines an operator cannot infer from the pane,
  # and it is changed in Providers, so the row is read-only rather than a
  # control whose save always refuses.
  #
  # Whether a call's hand-offs run in the chat's own conversation is a task
  # engine question too (M56 §5): the Realtime engine hands nothing off. The row
  # shows the value in force, so an unset key reads as the chat it means.
  #
  # So is a camera (M87 Phase 2, M117): only a task engine's hand-offs carry
  # what a call shows.
  defp realtime_engine_rows(config, snapshot, restart) do
    speaker = Map.fetch!(@speaking_engines, config.engine)

    [
      Row.new("realtime_backend", :text, "Backend",
        footer: "#{speaker} speaks and this answers. Change it in Providers.",
        value: realtime_backend(snapshot),
        read_only: true,
        restart: restart
      ),
      Row.new("realtime_conversation", :choice, "Voice calls join the chat",
        footer: "The call and the chat can then refer to each other.",
        value: RealtimeConfig.conversation(config),
        options: Enum.map(RealtimeConfig.conversations(), &conversation_option/1),
        restart: restart
      ),
      Row.new("realtime_camera_share", :toggle, "Share a camera",
        footer: "Only while it is on in a call. No picture is kept.",
        value: config.camera_share?,
        restart: restart
      )
    ]
  end

  # One key and one switch on every engine (M117): whether a call may see the
  # Mac's screen. Under a task engine the agent reads what the Mac shares at a
  # hand-off; under the Realtime engine the voice watches it when asked (M9.5).
  # Its label names no kind of computer, since a Linux daemon publishes it too.
  defp realtime_screen_row(config, restart) do
    Row.new("realtime_screen_share", :toggle, "Share your screen",
      footer: screen_share_footer(config.engine),
      value: config.screen_share?,
      restart: restart
    )
  end

  defp screen_share_footer("openai_realtime"),
    do: "Only when you ask for it in a call. It needs computer use."

  defp screen_share_footer(_task_engine),
    do: "Only while you share it in a call. No picture is kept."

  # Named, not hidden: this is the voice provider's own slot, and `secret.set`
  # writes it under that id from either pane. Grok's realtime endpoint takes an
  # API key only, which is why its footer says a sign-in is not enough.
  defp realtime_key_row(%{provider: "openai"}, snapshot) do
    [
      Row.new("openai_api_key", :secret, "OpenAI key",
        footer: "The key the OpenAI provider uses.",
        present: Source.secret_present?(snapshot, :openai_api_key),
        restart: Row.restart?(:providers)
      )
    ]
  end

  defp realtime_key_row(%{provider: "xai"}, snapshot) do
    [
      Row.new("xai_api_key", :secret, "SpaceXAI key",
        footer: "The key the SpaceXAI provider uses. A sign-in is not enough.",
        present: Source.secret_present?(snapshot, :xai_api_key),
        restart: Row.restart?(:providers)
      )
    ]
  end

  defp realtime_budget_rows(config, restart) do
    [
      Row.new("realtime_max_session_minutes", :number, "End a conversation after",
        value: config.max_session_minutes,
        min: 1,
        max: 240,
        step: 1,
        unit: "minutes",
        format: :minutes,
        restart: restart
      ),
      Row.new("realtime_persist_transcripts", :toggle, "Keep transcripts",
        value: config.persist_transcripts?,
        restart: restart
      )
    ]
  end

  defp transcription_choice_rows(block, backend, backend_options, restart, opts) do
    [
      Row.new("transcription_backend", :choice, "Transcribe with",
        footer: local_footer(backend, opts),
        value: backend,
        options: backend_options,
        restart: restart
      ),
      Row.new("transcription_model", :choice, "Model",
        value: Source.string(block, :model),
        options: model_options(backend),
        suggestions: true,
        restart: restart
      )
    ]
  end

  defp dictation_backend_row(chosen, in_force, offer, restart, opts) do
    live = Enum.map(TranscriptionRegistry.live_backends(), fn {name, _module} -> "#{name}" end)

    Row.new("dictation_backend", :choice, "Dictate with",
      footer: local_footer(in_force, opts),
      value: chosen,
      options: [Row.option("", "Same as voice notes") | offered(live, offer)],
      restart: restart
    )
  end

  defp speech_language_rows(_block, {:hidden, _sentence}, _restart, _opts), do: []

  defp speech_language_rows(block, _offer, restart, opts) do
    [
      Row.new("speech_language", :choice, "Speech language",
        footer: "Speech on your #{place(opts)} hears only this language.",
        value: Source.string(block, :speech_language, SpeechPacks.default_language()),
        options:
          Enum.map(SpeechPacks.languages(), fn {code, label} -> Row.option(code, label) end),
        restart: restart
      )
    ]
  end

  # What a row with on-device speech in force says the label cannot: that it is
  # still to be installed here, which an app answers by starting the install,
  # or, on an Always On server, where the sound goes.
  defp local_footer("local", opts) do
    case LocalTranscription.configured?(opts) do
      {:error, missing} when missing in [:sidecar_not_installed, :pack_not_installed] ->
        "Speech on your #{place(opts)} is not installed yet."

      _ready_or_unavailable ->
        if on_server?(opts),
          do: "Speech runs on your server, and the sound goes there and to no one else.",
          else: nil
    end
  end

  defp local_footer(_in_force, _opts), do: nil

  defp place(opts), do: if(on_server?(opts), do: "server", else: "computer")

  defp on_server?(opts), do: Keyword.get_lazy(opts, :always_on_server, &AlwaysOn.here?/0)

  # One key row, for the backend in force. Publishing every backend's slot would
  # ask an operator to store three keys to use one.
  defp transcription_key_row(snapshot, backend, restart) do
    case Map.fetch(@backend_secrets, backend) do
      {:ok, key} ->
        [
          Row.new(Atom.to_string(key), :secret, transcription_key_label(backend),
            footer: transcription_key_footer(backend),
            present: Source.secret_present?(snapshot, key),
            restart: restart
          )
        ]

      :error ->
        []
    end
  end

  defp transcription_key_label("deepgram"), do: "Deepgram key"
  defp transcription_key_label(_backend), do: "Transcription key"

  defp transcription_key_footer("deepgram"), do: nil

  defp transcription_key_footer(backend),
    do: "Used instead of the #{backend_label(backend)} provider's key."

  defp meetings_bot_rows(block, restart, opts) do
    [
      Row.new("meetings_enabled", :toggle, "Meeting notetaker",
        footer: lanes(Meetings.meet_here(opts)),
        value: Source.boolean(block, :enabled, false),
        restart: restart
      ),
      Row.new("meetings_bot_name", :text, "Bot name",
        value: Source.string(block, :bot_name, MeetingsConfig.default_bot_name()),
        restart: restart
      ),
      Row.new("meetings_announce", :toggle, "Announce when joining",
        value: Source.boolean(block, :announce, true),
        restart: restart
      ),
      Row.new("meetings_announce_message", :text, "Announcement",
        footer: "Blank uses the built-in line.",
        value: Source.string(block, :announce_message),
        restart: restart
      )
    ]
  end

  # After a move every app's Meetings pane is the server's, where Google Meet
  # is unavailable (M97 D24), so the switch says so there.
  defp lanes(:ok),
    do: "Google Meet needs the notetaker and a browser, Zoom the IDs below."

  defp lanes({:error, :meet_unavailable_on_server}), do: Meetings.meet_unavailable_sentence()

  defp meetings_zoom_rows(block, snapshot, restart) do
    [
      Row.new("meetings_zoom_account_id", :text, "Zoom account ID",
        value: Source.string(block, :zoom_account_id),
        restart: restart
      ),
      Row.new("meetings_zoom_client_id", :text, "Zoom client ID",
        value: Source.string(block, :zoom_client_id),
        restart: restart
      ),
      Row.new("meetings_zoom_client_secret", :secret, "Zoom client secret",
        present: Source.secret_present?(snapshot, :meetings_zoom_client_secret),
        restart: restart
      ),
      Row.new("meetings_zoom_ws_subscription_id", :text, "Zoom subscription ID",
        value: Source.string(block, :zoom_ws_subscription_id),
        restart: restart
      )
    ]
  end

  defp meetings_backend_row(block, backend_options, restart) do
    Row.new("meetings_transcription_backend", :choice, "Transcribe with",
      value: Source.string(block, :transcription_backend),
      options: [Row.option("", "Same as voice notes") | backend_options],
      restart: restart
    )
  end

  # One list, every catalog, each slug carrying the engine it selects. The
  # engine is a consequence of the model rather than a control of its own, so
  # the label is what tells an operator which wire they are choosing.
  defp model_option(model) do
    {:ok, engine} = RealtimeConfig.engine_for_model(model)

    Row.option(model, "#{model} · #{engine_label(engine)}")
  end

  defp voice_option(voice), do: Row.option(voice, String.capitalize(voice))

  defp effort_option(level), do: Row.option(level, Map.fetch!(@effort_labels, level))

  defp conversation_option(value),
    do: Row.option(value, Map.fetch!(@conversation_labels, value))

  # The primary route in one line, read from the same snapshot the Providers
  # pane projects and resolved by the same reader routing uses, so the two panes
  # cannot disagree about who answers. The three refusals stay distinct: a host
  # that never chose, a file with two primaries, and a hand-edited name no
  # provider registry knows are different facts with different fixes.
  defp realtime_backend(snapshot) do
    providers = Source.core(snapshot, :providers)
    agent = Source.core(snapshot, :agent)

    case PrimaryConfig.chosen_in(providers, agent) do
      {:ok, nil} -> "Not configured"
      {:ok, provider} -> realtime_backend_route(snapshot, provider)
      {:error, :multiple_primary} -> "More than one primary provider"
    end
  end

  defp realtime_backend_route(snapshot, provider) do
    case Descriptor.fetch(provider) do
      {:ok, descriptor} -> "#{descriptor.label} · #{backend_model(snapshot, provider)}"
      :error -> "Not a known provider"
    end
  end

  # The model the route would actually use: the operator's own pin, else the
  # catalog default the resolver falls back to, never a blank.
  defp backend_model(snapshot, provider) do
    ModelCatalog.effective_model(provider, Source.provider(snapshot, provider))
  end

  defp backend_names do
    Enum.map(TranscriptionRegistry.backends(), fn {name, _module} -> Atom.to_string(name) end)
  end

  # Every shipped backend. On-device speech is listed wherever this machine can
  # run it; on one with no build only where a configuration already names it,
  # disabled with the reason — and `settings.apply` refuses a disabled option in
  # that same sentence.
  defp backend_options(in_force, opts),
    do: offered(backend_names(), LocalTranscription.offer(in_force, opts))

  defp offered(backends, offer) do
    backends
    |> Enum.reject(&(&1 == "local" and match?({:hidden, _sentence}, offer)))
    |> Enum.map(&backend_option(&1, offer))
  end

  defp backend_option("local", {:shown, sentence}),
    do: Row.option("local", backend_label("local"), disabled: true, hint: sentence)

  defp backend_option(backend, _offer), do: Row.option(backend, backend_label(backend))

  defp backend_label(backend), do: TranscriptionRegistry.label(backend)

  # A modelless backend publishes no options, which is the truthful answer: the
  # endpoint runs one fixed model and takes no model parameter. An unknown
  # backend name has none either, and the choice row above still shows it as the
  # value in force.
  defp model_options(backend) do
    case TranscriptionRegistry.supported_models(backend) do
      {:ok, models} -> Enum.map(models, &Row.option(&1, &1))
      {:error, _reason} -> []
    end
  end
end
