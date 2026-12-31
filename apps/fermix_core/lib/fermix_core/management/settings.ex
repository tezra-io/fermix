defmodule FermixCore.Management.Settings do
  @moduledoc """
  The `settings.*` methods: the section inventory, one section's rows, a typed
  write, and the reload that clears an external change (M34 native setup §7.3).

  Values are data and belong to the daemon; flows are presentation and belong to
  the front-end. Every label, footer, option, bound and restart flag on this
  wire is the daemon's own, so a scalar added in Elixir reaches both doors with
  no second inventory to update.

  `sections/0` is the one enumerator: the wire, the browser door and the parity
  gate all walk it, and a section reachable through `get/2` that is absent from
  it fails the contract test rather than becoming a fourth hand-written list.

  Writes go through the same tails the browser door uses, so the external-change
  refusal, the secret securing and the baseline re-record apply identically from
  either door. Nothing here re-implements a refusal.
  """

  alias FermixCore.Auth.Redaction
  alias FermixCore.Browser.Config, as: BrowserConfig
  alias FermixCore.Computers.Switches, as: ComputerSwitches
  alias FermixCore.Home.Snapshot.Settings, as: SnapshotSettings
  alias FermixCore.Management.Accessories, as: AccessoryLink
  alias FermixCore.Management.Mobile, as: PhoneChannel
  alias FermixCore.Management.PhoneCalls, as: PhoneCallFacts
  alias FermixCore.Management.Settings.Accessories
  alias FermixCore.Management.Settings.AnswerMap
  alias FermixCore.Management.Settings.Assistant
  alias FermixCore.Management.Settings.Browser
  alias FermixCore.Management.Settings.Channels
  alias FermixCore.Management.Settings.CodingMachine
  alias FermixCore.Management.Settings.Cues, as: CuesSection
  alias FermixCore.Management.Settings.Mobile
  alias FermixCore.Management.Settings.PhoneCalls
  alias FermixCore.Management.Settings.Providers
  alias FermixCore.Management.Settings.Row
  alias FermixCore.Management.Settings.Secrets
  alias FermixCore.Management.Settings.Snapshots
  alias FermixCore.Management.Settings.Source
  alias FermixCore.Management.Settings.ThisComputer
  alias FermixCore.Management.Settings.Tools
  alias FermixCore.Management.Settings.Traces
  alias FermixCore.Management.Settings.Voice
  alias FermixCore.Meetings.Config, as: MeetingsConfig
  alias FermixCore.PhoneCalls.Config, as: PhoneCallsConfig
  alias FermixCore.Readiness
  alias FermixCore.Realtime.Config, as: RealtimeConfig
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Setup.MachineFile
  alias FermixCore.Setup.RestartState
  alias FermixCore.Setup.Wizard

  require Logger

  @families [
    Providers,
    Assistant,
    # Right after Assistant, whose Memory section it follows in the memory pane.
    Traces,
    Channels,
    Mobile,
    CuesSection,
    Voice,
    PhoneCalls,
    Accessories,
    # Before Tools: both apps draw the coding pane's sections in this order,
    # this machine's own approval first, then the home's preferred tool.
    CodingMachine,
    Tools,
    Browser,
    Secrets,
    Snapshots,
    ThisComputer
  ]

  # The host the coding section's words name, which rows a client asks for and who
  # asks, whether it is a draw, and what a test has the terminal requests' switch say.
  @coding_machine_opts [
    :macos?,
    :server_primary?,
    :coding_v,
    :actor,
    :look?,
    :terminal_requests
  ]

  @type section :: %{id: String.t(), pane: String.t(), title: String.t()}
  @type write_error ::
          {:invalid_params, String.t(), String.t()}
          | {:unknown_section, String.t()}
          | {:external_change, [String.t()]}
          | {:config_unreadable, String.t()}

  @doc """
  Every section this daemon can serve, ordered, with the pane it renders under.

  A section a home needs a Mac for (`channels.imessage`) is absent without one,
  and Backup settings (`snapshots`) off an Always On server's primary.
  `macos?:` names the host and `server_primary?:` the server, for a test.
  """
  @spec sections(keyword()) :: [section()]
  def sections(opts \\ []) when is_list(opts),
    do: Enum.flat_map(@families, &family_sections(&1, opts))

  @doc "Whether the named section exists."
  @spec section?(String.t(), keyword()) :: boolean()
  def section?(section, opts \\ []) when is_binary(section) and is_list(opts),
    do: family(section, opts) != nil

  @doc """
  One section's rows.

  Exactly one section per call, which is what keeps every result inside the
  published depth budget.
  """
  @spec get(String.t(), keyword()) :: {:ok, map()} | {:error, {:unknown_section, String.t()}}
  def get(section, opts \\ []) when is_binary(section) and is_list(opts) do
    case family(section, opts) do
      nil -> {:error, {:unknown_section, section}}
      module -> {:ok, view(section, module, opts)}
    end
  end

  @doc """
  What an owner reads each secret as outside its row, by the id `secret.set`
  takes: the label its row shows, with the section's title after it when the
  label does not name it ("Anthropic key", "Bot token in Telegram"). The first
  section that shows a secret names it; a secret no section shows has no name
  here. `opts` as `get/2`'s.
  """
  @spec secret_names(keyword()) :: %{String.t() => String.t()}
  def secret_names(opts \\ []) when is_list(opts) do
    snapshot = snapshot(opts)

    for %{id: id, title: title} <- sections(opts),
        row <- family_rows(family(id, opts), id, snapshot, opts),
        row["kind"] == "secret",
        reduce: %{} do
      names -> Map.put_new(names, row["key"], secret_name(row["label"], title))
    end
  end

  defp secret_name(label, title) do
    if String.contains?(label, title), do: label, else: "#{label} in #{title}"
  end

  @doc """
  Applies changed keys to one section.

  Every value is checked against the row it names before anything is written, so
  a refused key never leaves half a change behind. The phone channel's switch
  and the accessory link's are applied the moment they are written: a write
  that moves one starts or stops its subtree (M51 §5.5, M91 E3), and
  `:mobile_switch` and `:accessories_switch` replace those calls in a test.
  Phone calls' switch is applied the same way, once its write has landed
  (M94 §12): off stops new calls, ends what has not dialed and asks a live
  call to end, on reopens admission; `:phone_calls_switch` replaces it in a
  test, and `:phone_calls` names the call facts' seams for the section's rows.

  Terminal requests are turned on and off by the process that owns them, which can
  take minutes: the write answers with what came of it, or that it goes on, inside
  the time an app waits (`Settings.TerminalRequests`).
  """
  @spec apply(String.t(), map(), keyword()) :: {:ok, map()} | {:error, write_error()}
  def apply(section, values, opts \\ [])
      when is_binary(section) and is_map(values) and is_list(opts) do
    with {:ok, module} <- fetch_family(section, opts),
         rows = family_rows(module, section, snapshot(opts), opts),
         {:ok, answers} <- answers(section, rows, values) do
      write(section, answers, Map.keys(values), opts)
    end
  end

  @doc "Every row kind and number format this contract publishes."
  @spec vocabulary() :: %{kinds: [Row.kind()], formats: [atom()]}
  def vocabulary, do: %{kinds: Row.kinds(), formats: Row.formats()}

  @doc """
  Re-reads the settings file and pushes it into application environment.

  The one action behind `Reload settings from disk`, and the only member of the
  write family allowed while an external change stands. The third step is what
  clears the state: applying a snapshot writes no file and records nothing, so
  without re-recording the baseline the one offered remedy would leave every
  write refusing. A reload that moves the phone channel's switch applies it, as a
  write does, and logs a channel that did not follow it.
  """
  @spec reload(keyword()) :: {:ok, map()} | {:error, write_error()}
  def reload(opts \\ []) when is_list(opts) do
    case RestartState.load_persisted() do
      {:ok, persisted} -> apply_reload(persisted, opts)
      {:error, sentence} -> {:error, {:config_unreadable, sentence}}
    end
  end

  @doc "The restart state as every write result carries it."
  @spec restart() :: map()
  def restart do
    state = RestartState.restart()

    %{
      "required" => state.required,
      "reasons" => Enum.map(state.reasons, &%{"section" => &1.section, "sentence" => &1.sentence})
    }
  end

  @doc "Readiness as every write result carries it: the status and how many failures stand."
  @spec readiness() :: map()
  def readiness do
    report = Readiness.report()

    %{
      "status" => Atom.to_string(report.status),
      "failure_count" => length(report.failures)
    }
  end

  defp apply_reload(persisted, opts) do
    before = ConfigStore.current_snapshot()
    :ok = ConfigStore.apply_snapshot(persisted, Keyword.take(opts, [:supervised]))
    :ok = RestartState.record_persisted_baseline()

    current = ConfigStore.current_snapshot()

    for sentence <-
          mobile_switch(before, current, opts) ++
            reach_switch(before, current, opts) ++
            accessories_switch(before, current, opts) ++
            phone_calls_switch(before, current, opts) ++ misplaced_machine_settings(),
        do: Logger.warning("settings reload: #{sentence}")

    {:ok,
     %{
       "reloaded" => true,
       "restart" => restart(),
       "readiness" => readiness(),
       "config_state" => config_state_word()
     }}
  end

  # This computer's own settings are read from machine.toml alone (M97 §4),
  # and the outside-edit check compares both files joined, so one written into
  # config.toml by hand would be ignored without a word: the reload names it.
  defp misplaced_machine_settings do
    case ConfigStore.misplaced_machine_settings(ConfigStore.fermix_home()) do
      {:ok, []} -> []
      {:ok, names} -> [MachineFile.misplaced_notice(names)]
      {:error, reason} -> ["config.toml could not be read again: #{inspect(reason)}"]
    end
  end

  defp config_state_word do
    case RestartState.config_state() do
      :clear -> "clear"
      {:external_change, _sections} -> "external_change"
      {:config_unreadable, _sentence} -> "config_unreadable"
    end
  end

  defp view(section, module, opts) do
    snapshot = snapshot(opts)
    %{id: id, title: title} = Enum.find(family_sections(module, opts), &(&1.id == section))

    # A read is a draw, unless who reads says that nobody is shown it.
    drawn = Keyword.put_new(opts, :look?, true)

    %{"id" => id, "title" => title, "rows" => family_rows(module, section, snapshot, drawn)}
  end

  defp answers(section, rows, values) do
    Enum.reduce_while(values, {:ok, AnswerMap.context(section)}, fn {key, value}, {:ok, acc} ->
      case answer(section, rows, key, value) do
        {:ok, answer} -> {:cont, {:ok, acc ++ [answer]}}
        {:error, sentence} -> {:halt, {:error, {:invalid_params, key, sentence}}}
      end
    end)
  end

  defp answer(section, rows, key, value) do
    case Enum.find(rows, &(&1["key"] == key)) do
      nil -> {:error, "This section has no setting by that name."}
      row -> AnswerMap.answer(section, row, value)
    end
  end

  # The normalizers behind every writer raise on a value they refuse, and their
  # message is the operator-facing sentence. Rescued around the write itself and
  # nowhere wider: an exception out of this call is a statement about the value
  # that was sent, and letting it through would answer `internal_error` for what
  # is an ordinary refusal.
  defp write(section, answers, keys, opts) do
    before = ConfigStore.current_snapshot()

    case guarded_commit(AnswerMap.writer(section), answers, field(section, keys), opts) do
      {:ok, {:said, sentences}} -> {:ok, said(applied(keys, before, opts), sentences)}
      {:ok, _report} -> {:ok, applied(keys, before, opts)}
      {:error, reason} -> {:error, write_error(section, reason)}
    end
  end

  defp said(applied, sentences), do: Map.update!(applied, "side_effects", &(&1 ++ sentences))

  # The browser writer checks the merged block before it writes and answers a
  # value it refuses in the browser's own sentence, which names the control the
  # operator used exactly as a normalizer's raised message does. The cues
  # writer names the row its refusal is about, which a multi-key write cannot.
  defp guarded_commit(writer, answers, field, opts) do
    case commit(writer, answers, opts) do
      {:error, {:invalid_value, sentence}} -> {:error, {:refused, field, sentence}}
      {:error, {:invalid_value, row, sentence}} -> {:error, {:refused, row, sentence}}
      result -> result
    end
  rescue
    exception in [ArgumentError] ->
      {:error, {:refused, field, Exception.message(exception)}}
  end

  # The field a refusal names. One key sent is the ordinary case from a pane,
  # where the operator changed one control, and naming it puts the sentence
  # under that control; a multi-key write can only honestly name the section.
  defp field(_section, [key]), do: key
  defp field(section, _keys), do: section

  # The one writer whose words name the host, and that waits for something.
  defp commit(:coding_machine, answers, opts) do
    kept = [:macos?, :server_primary?, :save_ms, :terminal_requests_switch]
    CodingMachine.save(answers, Keyword.take(opts, kept))
  end

  defp commit(writer, answers, _opts), do: commit(writer, answers)

  defp commit(:wizard, answers) do
    state = Wizard.report().wizard
    Wizard.save_answers(state, answers)
  end

  defp commit(:meetings, answers), do: MeetingsConfig.save(answers)
  defp commit(:phone_calls, answers), do: PhoneCalls.save(answers)
  defp commit(:cues, answers), do: CuesSection.save(answers)
  defp commit(:browser, answers), do: BrowserConfig.save(answers)
  defp commit(:snapshots, answers), do: SnapshotSettings.save(answers)
  defp commit(:computer, answers), do: ComputerSwitches.save(answers)

  defp commit(:sandbox, answers) do
    Wizard.set_sandbox_overrides(
      sandbox_atom(answers, :sandbox_mode),
      sandbox_atom(answers, :sandbox_profile),
      Keyword.get(answers, :sandbox_env_allow)
    )
  end

  defp sandbox_atom(answers, key) do
    case Keyword.get(answers, key) do
      value when is_binary(value) -> String.to_existing_atom(value)
      nil -> nil
    end
  end

  defp write_error(section, {:external_change, _sections}), do: {:external_change, [section]}
  defp write_error(_section, {:config_unreadable, sentence}), do: {:config_unreadable, sentence}
  defp write_error(_section, {:refused, field, sentence}), do: {:invalid_params, field, sentence}

  # The residue. A writer that refuses for anything else answers with its own
  # internal term, which names files on the operator's disk, so it goes to the
  # daemon log and the published sentence stays fixed.
  defp write_error(section, reason) do
    Logger.error(
      "management settings: #{section} could not be saved: #{Redaction.format(reason)}"
    )

    {:invalid_params, section, "The change could not be saved. See the daemon log."}
  end

  defp applied(keys, before, opts) do
    current = ConfigStore.current_snapshot()
    switch = engine_switch(before, current)
    mobile = mobile_switch(before, current, opts)
    {phone_keys, phone_sentences} = phone_calls_voice(keys, before, current)

    %{
      "applied" => keys ++ derived_keys(keys, switch) ++ phone_keys,
      "restart" => restart(),
      "readiness" => readiness(),
      "side_effects" =>
        side_effects(before, current, switch) ++
          phone_sentences ++
          mobile ++
          reach_switch(before, current, opts) ++
          accessories_switch(before, current, opts) ++
          phone_calls_switch(before, current, opts)
    }
  end

  # Phone calls' engine carries the saved voice with it as Talk to Fermix's
  # does (`Settings.PhoneCalls.save/1`, M108 §09), so a voice the write moved
  # that the owner did not send is named and said as that engine change says
  # its own. The engine is the row they chose, so it is not said back.
  defp phone_calls_voice(keys, before, current) do
    previous = phone_calls_config(before)
    now = phone_calls_config(current)
    moved? = previous.engine != now.engine and previous.voice != now.voice

    if moved? and "phone_calls_voice" not in keys,
      do: {["phone_calls_voice"], voice_sentence(previous.voice, now.voice)},
      else: {[], []}
  end

  defp phone_calls_config(snapshot),
    do: snapshot |> Source.core(:phone_calls) |> PhoneCallsConfig.normalize()

  # Phone calls' switch is live (M94 §12), and its runtime half runs only once
  # the section's write has landed, so a write that failed stops nothing. Off
  # closes admission in the call manager, ends what has not dialed and asks a
  # live call to end; on reopens admission. What it did that the owner did not
  # type is said in their words.
  defp phone_calls_switch(before, current, opts) do
    now = phone_calls_on?(current)

    if phone_calls_on?(before) == now,
      do: [],
      else: Keyword.get(opts, :phone_calls_switch, &PhoneCallFacts.apply_enabled/1).(now)
  end

  defp phone_calls_on?(snapshot),
    do: snapshot |> Source.core(:phone_calls) |> Keyword.get(:enabled, false) == true

  # The accessory link's switch is live (M91 E3), as the phone's is: a write or
  # a reload that moves it starts or stops the link at once, and a link that
  # did not follow is said in the daemon's words.
  defp accessories_switch(before, current, opts) do
    now = accessories_on?(current)

    if accessories_on?(before) == now do
      []
    else
      case Keyword.get(opts, :accessories_switch, &AccessoryLink.apply_enabled/1).(now) do
        :ok -> []
        {:error, sentence} when is_binary(sentence) -> [sentence]
      end
    end
  end

  defp accessories_on?(snapshot),
    do: snapshot |> Source.channel(:accessories) |> Keyword.get(:enabled, false) == true

  # The paired phone's channel (`:mobile`) switch is live (M51 §5.5): a write
  # or a reload that moves it starts or stops the channel at once, and a
  # channel that did not follow it is said in the daemon's words. Nothing is
  # called when it did not move.
  defp mobile_switch(before, current, opts) do
    now = mobile_on?(current)

    if mobile_on?(before) == now do
      []
    else
      case Keyword.get(opts, :mobile_switch, &PhoneChannel.apply_enabled/1).(now) do
        :ok -> []
        {:error, sentence} when is_binary(sentence) -> [sentence]
      end
    end
  end

  defp mobile_on?(snapshot),
    do: snapshot |> Source.channel(:mobile) |> Keyword.get(:enabled, false) == true

  # Reach from anywhere is live too (M62 D4), within a phone channel that runs:
  # a channel that is off has no reach to switch and reads it when it starts,
  # and turning the channel itself on or off carries its reach with it.
  defp reach_switch(before, current, opts) do
    now = reach_on?(current)

    if mobile_on?(before) and mobile_on?(current) and reach_on?(before) != now do
      case Keyword.get(opts, :mobile_reach_switch, &PhoneChannel.apply_iroh/1).(now) do
        :ok -> []
        {:error, sentence} when is_binary(sentence) -> [sentence]
      end
    else
      []
    end
  end

  defp reach_on?(snapshot),
    do: snapshot |> Source.channel(:mobile) |> Keyword.get(:iroh, true) == true

  # The voice engine before and after the write, or `nil` when it did not move.
  # It is the one write in this daemon that rewrites keys of its own section, so
  # it is resolved once and read by both of the answers that describe it.
  defp engine_switch(before, current) do
    previous = realtime_block(before)
    now = realtime_block(current)

    if realtime_engine(previous) == realtime_engine(now), do: nil, else: {previous, now}
  end

  # Keys the daemon wrote that the operator did not send. The model selects the
  # engine, and the engine owns whether reasoning effort is a setting at all, so
  # a client that rendered back only the keys it sent would leave rows of this
  # very section showing values nobody asked for. `realtime_engine` is on this
  # list and is not a row: it is the derived key the section is scoped by, and a
  # client that reloads the section on seeing it draws the right rows.
  @realtime_derived [
    {:engine, "realtime_engine"},
    {:model, "realtime_model"},
    {:voice, "realtime_voice"},
    {:reasoning_effort, "realtime_reasoning_effort"},
    {:conversation, "realtime_conversation"},
    {:camera_share, "realtime_camera_share"}
  ]

  defp derived_keys(_keys, nil), do: []

  defp derived_keys(keys, {previous, now}) do
    for {key, row} <- @realtime_derived,
        row not in keys,
        derived_value(previous, key) != derived_value(now, key),
        do: row
  end

  # The camera row shows the value in force, so a key first written by a move
  # between Live and Grok moves no row.
  defp derived_value(block, :camera_share), do: camera_share(block)
  defp derived_value(block, key), do: Keyword.get(block, key)

  # Changes the operator did not type, in the daemon's own words. Two rules, and
  # both are real: choosing a transcription backend snaps the shared model key to
  # that backend's default (the key is shared across backends and an
  # OpenAI-shaped model on Deepgram fails at the provider), and choosing a voice
  # model of another engine moves the engine, the voice, the reasoning effort,
  # the conversation and the camera switch with it.
  defp side_effects(before, current, switch) do
    transcription_side_effects(before, current) ++ engine_side_effects(switch)
  end

  defp transcription_side_effects(before, current) do
    previous = transcription_model(before)
    now = transcription_model(current)

    if previous != now and now != "" do
      ["The voice notes model changed to #{now}."]
    else
      []
    end
  end

  defp engine_side_effects(nil), do: []

  defp engine_side_effects({previous, now}) do
    engine_sentence(realtime_engine(now)) ++
      voice_sentence(Keyword.get(previous, :voice), Keyword.get(now, :voice)) ++
      effort_sentence(
        Keyword.has_key?(previous, :reasoning_effort),
        Keyword.has_key?(now, :reasoning_effort)
      ) ++
      conversation_sentence(
        Keyword.has_key?(previous, :conversation),
        Keyword.has_key?(now, :conversation)
      ) ++
      camera_share_sentence(camera_share(previous), camera_share(now))
  end

  # The model is what the operator picked, so naming it back would only repeat
  # them. The engine is the consequence they did not type, and it is why the
  # rows below the model changed.
  defp engine_sentence(engine), do: ["The engine changed to #{Voice.engine_label(engine)}."]

  # Unlike the model, a voice usually survives a switch between the OpenAI
  # engines: only a Live-only voice has to move, so the sentence fires on the
  # change rather than on the switch.
  defp voice_sentence(same, same), do: []
  defp voice_sentence(_previous, voice), do: ["The voice changed to #{voice}."]

  defp effort_sentence(same, same), do: []

  defp effort_sentence(true, false),
    do: ["Reasoning effort was removed because this engine does not use it."]

  defp effort_sentence(false, true),
    do: ["Reasoning effort was restored because this engine uses it."]

  # A task-engine setting, so only the journey to Realtime moves it, and only a
  # value the owner chose is there to lose: back on a task engine an unset key
  # means the chat.
  defp conversation_sentence(true, false),
    do: ["Whether voice calls join the chat was reset because this engine does not use it."]

  defp conversation_sentence(_previous, _now), do: []

  # A task-engine setting (M87 Phase 2, M117): the journey onto the Realtime
  # engine, whose calls show no camera, drops it, and the journey back puts it
  # on. A switch the owner turned off on Live stays off on Grok and is no news.
  defp camera_share_sentence(previous, nil) when is_boolean(previous),
    do: ["Camera sharing during calls was removed because this engine does not use it."]

  defp camera_share_sentence(nil, true),
    do: ["Camera sharing during calls was turned on because this engine uses it."]

  defp camera_share_sentence(_previous, _now), do: []

  # The switch in force: `nil` under the Realtime engine, where it is no
  # setting, and otherwise the key, whose absence is the struct default, on.
  defp camera_share(block) do
    if RealtimeConfig.hands_off_tasks?(%RealtimeConfig{engine: realtime_engine(block)}),
      do: Keyword.get(block, :camera_share, %RealtimeConfig{}.camera_share?) == true,
      else: nil
  end

  defp transcription_model(snapshot) do
    snapshot
    |> Map.get(:fermix_core, [])
    |> Keyword.get(:transcription, [])
    |> Keyword.get(:model, "")
    |> to_string()
  end

  defp realtime_block(snapshot) do
    snapshot |> Map.get(:fermix_core, []) |> Keyword.get(:realtime, [])
  end

  # An absent engine is the struct default, which is how a first write to a home
  # that has none, and a configuration written before the engine axis existed,
  # both read as Realtime rather than as a switch nobody made.
  defp realtime_engine(block) do
    case Keyword.get(block, :engine) do
      engine when is_binary(engine) -> engine
      _absent -> %RealtimeConfig{}.engine
    end
  end

  defp snapshot(opts), do: Keyword.get_lazy(opts, :snapshot, &ConfigStore.current_snapshot/0)

  defp fetch_family(section, opts) do
    case family(section, opts) do
      nil -> {:error, {:unknown_section, section}}
      module -> {:ok, module}
    end
  end

  # Channels and Accessories have sections that exist on one platform only,
  # This computer's exists on a linked computer only, Backup settings on an
  # Always On server's primary only, the screen's sections off one, and this
  # machine's coding approval only off a computer (named for the host), so
  # they are handed the options that name the host; every other family is the
  # same everywhere.
  defp family(section, opts), do: Enum.find(@families, &family_owns?(&1, section, opts))

  defp family_owns?(Channels, section, opts), do: Channels.owns?(section, opts)
  defp family_owns?(Accessories, section, opts), do: Accessories.owns?(section, opts)
  defp family_owns?(ThisComputer, section, opts), do: ThisComputer.owns?(section, opts)
  defp family_owns?(CodingMachine, section, opts), do: CodingMachine.owns?(section, opts)
  defp family_owns?(Snapshots, section, opts), do: Snapshots.owns?(section, opts)
  defp family_owns?(Tools, section, opts), do: Tools.owns?(section, opts)
  defp family_owns?(module, section, _opts), do: module.owns?(section)

  defp family_sections(Channels, opts), do: Channels.sections(opts)
  defp family_sections(Accessories, opts), do: Accessories.sections(opts)
  defp family_sections(ThisComputer, opts), do: ThisComputer.sections(opts)
  defp family_sections(CodingMachine, opts), do: CodingMachine.sections(opts)
  defp family_sections(Snapshots, opts), do: Snapshots.sections(opts)
  defp family_sections(Tools, opts), do: Tools.sections(opts)
  defp family_sections(module, _opts), do: module.sections()

  # The search section offers place search's backends as this build can run
  # them, so Tools is also handed the build's host value when a caller names it,
  # and the history promise's facts (`ComputerHistory.Promise.facts/2`) a test names;
  # its computer use section leaves the switch to This computer on a linked
  # computer (`computer?:`), and its coding section offers the harnesses there are
  # (`harnesses:`).
  # This machine's coding approval and This computer's rows follow the host
  # (`macos?:`), which a test names.
  defp family_rows(Tools, section, snapshot, opts),
    do:
      Tools.rows(
        section,
        snapshot,
        Keyword.take(opts, [
          :host,
          :promise,
          :computers_opts,
          :coding_v,
          :computer?,
          :harnesses
        ])
      )

  defp family_rows(CodingMachine, section, snapshot, opts),
    do:
      CodingMachine.rows(
        section,
        snapshot,
        Keyword.take(opts, @coding_machine_opts)
      )

  defp family_rows(ThisComputer, section, snapshot, opts),
    do: ThisComputer.rows(section, snapshot, Keyword.take(opts, [:macos?, :coding_v]))

  # The switch's footer says more on an Always On server, which a test names.
  defp family_rows(Traces, section, snapshot, opts),
    do: Traces.rows(section, snapshot, Keyword.take(opts, [:server_primary?]))

  # The status row reads the call records, the call manager and the clock,
  # which a test names (`:phone_calls`).
  defp family_rows(PhoneCalls, section, snapshot, opts),
    do: PhoneCalls.rows(section, snapshot, Keyword.take(opts, [:phone_calls]))

  # Speech on the computer is offered by whether this machine has a build for
  # it, and its rows say where it runs, which a test names.
  defp family_rows(Voice, section, snapshot, opts),
    do: Voice.rows(section, snapshot, Keyword.take(opts, [:releases, :always_on_server]))

  defp family_rows(module, section, snapshot, _opts), do: module.rows(section, snapshot)
end
