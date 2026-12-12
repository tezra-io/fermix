defmodule FermixCore.Management.Settings.PhoneCalls do
  @moduledoc """
  The `phone_calls` section, Settings, Phone calls (M94 §12, M108 §09): the
  owner's six settings of `[fermix_core.phone_calls]` (decision D5), the
  summary the engine publishes beside them, and the key the chosen engine
  calls with.

  The rows: whether Fermix may place calls; the summary of where phone calls
  stand (`Management.PhoneCalls.summary/1`, read-only); the engine that calls,
  a choice of one option per certified engine (`CarrierProfile`), each named
  as it calls (`Management.PhoneCalls.engine_label/1`), GPT-Live the default
  and what a home that never chose reads as; the voice the people called
  hear, from the chosen engine's one catalog (`PhoneCalls.Config.voices/1`);
  the owner's caller number; the Telnyx connection's username; its password,
  a secret row bound to `:phone_calls_sip_password`, which both engines
  share; and the chosen engine's key, a second row for its provider's own
  secret (`key_row/2`: `openai_api_key` on GPT-Live, `xai_api_key` on Grok,
  the ones the provider and Talk to Fermix already use), never a second
  credential, shown whichever provider Talk to Fermix uses. Only the chosen
  engine's key is a row, as Talk to Fermix publishes only its own engine's: a
  pane that showed both would ask the owner to store a key no call reads. The
  model and the trunk address, the limits and the retention are constants of
  the engine (the profile the section runs on and `PhoneCalls.Limits`) and no
  rows.

  The section is the home's, not a computer's: it is no machine section, so
  after a move every app shows the server's. It is its own: no row here reads
  or writes `[fermix_core.realtime]`, and a write here never touches it.

  No row asks for a restart (`[fermix_core.phone_calls]` is not boot-bound),
  except the key, whose write is its provider's and carries the provider
  section's restart rule wherever its row is shown. A change of engine needs
  none: admission reads the section for every call, and the wiring the
  composition root hands the subtree serves every certified engine. A call
  already admitted keeps the engine its row names, so a change mid-call moves
  only the next call and holds nothing: the credentials that call reads stay
  held by its own profile (`PhoneCalls.CallHold`). The switch is live:
  `Management.Settings` applies it once the write lands
  (`Management.PhoneCalls.apply_enabled/2`), in the same operation.

  `save/1` is the section's one writer. A value is checked with
  `PhoneCalls.Config.validate/1`, whose reasons are said here in the owner's
  words, before anything is written, then the section is committed through
  the wizard's shared write tail, as every section's write is. A change of
  engine carries the saved voice with it as a change of Talk to Fermix's
  engine does (`Setup.Wizard`'s engine switch): a voice the new engine also
  has is kept, a voice it lacks becomes its default, and a voice answered
  with the engine is merged on top and checked against it. `preview/3` is
  the same rule for a form that redraws an engine change before it is saved.
  """

  alias FermixCore.Management.PhoneCalls, as: PhoneCallFacts
  alias FermixCore.Management.Settings.Row
  alias FermixCore.Management.Settings.Source
  alias FermixCore.PhoneCalls.CarrierProfile
  alias FermixCore.PhoneCalls.Config
  alias FermixCore.Providers.Descriptor
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Setup.Wizard

  @section %{id: "phone_calls", pane: "phone_calls", title: "Phone calls"}
  @prefix "phone_calls_"
  # An invented number in the 555-01XX range, which NANPA keeps for fiction.
  @example_number "+12125550142"

  @refusals %{
    caller_number: %{
      not_e164: "Enter your Telnyx number in international form: a plus sign, then its digits.",
      not_nanp_number:
        "That is not a number Fermix can call from. Enter the US number you " <>
          "bought from Telnyx.",
      destination_not_us:
        "Phone calls come from a US number. Enter the US number you bought " <>
          "from Telnyx.",
      emergency_or_special_number:
        "That is an emergency, service, toll-free or premium " <>
          "number. Enter the US number you bought from Telnyx."
    },
    sip_username: %{
      too_long:
        "That username is longer than a connection username can be. Copy it again " <>
          "from your Telnyx connection.",
      control_characters:
        "A connection username is one line. Copy it again from your " <>
          "Telnyx connection."
    }
  }
  @plain_text_sentence "This setting takes plain text."
  @engine_sentence "Choose one of the engines listed."
  @voice_sentence "Choose one of the voices listed."
  @switch_sentence "This switch is on or off."

  # Each row says only what the owner would get wrong or miss without it
  # (M94 §12): a constant says at most one line, and nothing is said twice.
  # What a call can run to and what is kept of it are Fermix's to tell when
  # asked (the self-knowledge reference), not lines under the switch.
  @enabled_footer "Lets Fermix place calls from your Telnyx number when you ask."
  # Either engine calls whichever one Talk to Fermix speaks with (M108 §09).
  @engine_footer "Talk to Fermix keeps its own engine."
  # The number you dial from, not your own phone's.
  @caller_number_footer "The number you bought from Telnyx."
  # One line for the pair, under the first: both are the connection's, never
  # the Telnyx login.
  @connection_footer "Both come from your Telnyx credential connection, not your Telnyx login."

  @doc "The one section this module owns."
  @spec sections() :: [%{id: String.t(), pane: String.t(), title: String.t()}]
  def sections, do: [@section]

  @doc "Whether this module owns the named section."
  @spec owns?(String.t()) :: boolean()
  def owns?(section) when is_binary(section), do: section == @section.id

  @doc """
  The rows of the owned section. `opts[:phone_calls]` reaches
  `Management.PhoneCalls.summary/1` (its ledger, call manager and clock), for
  a test; the settings methods pass none.
  """
  @spec rows(String.t(), Source.snapshot(), keyword()) :: [Row.t()]
  def rows(section, snapshot, opts \\ [])

  def rows("phone_calls", snapshot, opts) when is_map(snapshot) and is_list(opts) do
    config = Config.normalize(Source.core(snapshot, :phone_calls))
    profile = Config.profile(config)
    restart = Row.restart?(:phone_calls)

    [
      Row.new("phone_calls_enabled", :toggle, "Phone calls",
        footer: @enabled_footer,
        value: config.enabled,
        restart: restart
      ),
      status_row(config, Keyword.get(opts, :phone_calls, []), restart),
      Row.new("phone_calls_engine", :choice, "Calls with",
        footer: @engine_footer,
        value: config.engine,
        options: Enum.map(CarrierProfile.all(), &engine_option/1),
        restart: restart
      )
    ] ++ setup_rows(config, profile, snapshot, restart)
  end

  # One option per certified engine, the default's first, named as it calls.
  defp engine_option(%CarrierProfile{} = profile),
    do: Row.option(profile.voice_engine, PhoneCallFacts.engine_label(profile))

  defp setup_rows(config, profile, snapshot, restart) do
    [
      Row.new("phone_calls_voice", :choice, "Voice",
        value: config.voice,
        options: Enum.map(Config.voices(profile), &Row.option(&1, String.capitalize(&1))),
        restart: restart
      ),
      Row.new("phone_calls_caller_number", :text, "Caller number",
        footer: @caller_number_footer,
        example: @example_number,
        value: config.caller_number || "",
        restart: restart
      ),
      Row.new("phone_calls_sip_username", :text, "Connection username",
        footer: @connection_footer,
        value: config.sip_username || "",
        restart: restart
      ),
      Row.new("phone_calls_sip_password", :secret, "Connection password",
        present: Source.secret_present?(snapshot, :phone_calls_sip_password),
        restart: restart
      ),
      key_row(profile, snapshot)
    ]
  end

  # A second row for the key the profile's calls authenticate with: its
  # provider's own secret, under the label and id the provider's section
  # gives it, so a change here is a change there, and its restart rule is
  # that section's.
  defp key_row(%CarrierProfile{api_key_provider: provider}, snapshot) do
    %Descriptor{label: label, secrets: [key]} = Descriptor.fetch!(provider)

    Row.new(Atom.to_string(key), :secret, "#{label} key",
      footer: "The #{label} provider's own key: changing it here changes it there.",
      present: Source.secret_present?(snapshot, key),
      restart: Row.restart?(:providers)
    )
  end

  # Read from the same snapshot as the key rows beside it, so the summary and
  # the rows never disagree about which credential is missing.
  # The summary `phone_calls.status` publishes, of the section's own config:
  # whether the credentials are stored and can be sent is read where
  # `PhoneCalls.Readiness.current/1` reads it, the one place both come from.
  defp status_row(config, phone_opts, restart) do
    {label, sentence} = phone_opts |> Keyword.put(:config, config) |> summary()

    Row.new("phone_calls_status", :text, "Status",
      footer: sentence,
      value: label,
      read_only: true,
      restart: restart
    )
  end

  defp summary(opts) do
    case PhoneCallFacts.summary(opts) do
      {:ok, %{"label" => label, "sentence" => sentence}} -> {label, sentence}
      {:error, {:unavailable, _capability, sentence}} -> {"Unreadable", sentence}
    end
  end

  @doc """
  Writes one `settings.apply` of the section. `answers` are the section's own
  keys (`enabled`, `engine`, `voice`, `caller_number`, `sip_username`); an
  `engine` that differs from the saved one moves the saved voice with it (the
  module doc); a value the section refuses answers `{:invalid_value, row,
  sentence}` and writes nothing.
  """
  @spec save(keyword()) ::
          {:ok, map()} | {:error, {:invalid_value, String.t(), String.t()} | term()}
  def save(answers) when is_list(answers) do
    snapshot = ConfigStore.current_snapshot()

    block =
      snapshot
      |> block()
      |> switch_engine(Keyword.get(answers, :engine))
      |> Keyword.merge(answers)

    with :ok <- check(block), do: snapshot |> put_block(block) |> Wizard.commit_snapshot()
  end

  @doc """
  `snapshot` as the section reads with `engine` chosen and the form's `voice`
  carried to it by `save/1`'s rule: kept where `engine` has it, else that
  engine's default. For a form that redraws the rows of an engine change
  before it is saved, as Talk to Fermix's form redraws its voices; it writes
  and checks nothing. `engine` is one `CarrierProfile` certifies and `voice`
  one the form showed, which a surface takes from the rows it drew.
  """
  @spec preview(Source.snapshot(), String.t(), String.t()) :: Source.snapshot()
  def preview(snapshot, engine, voice)
      when is_map(snapshot) and is_binary(engine) and is_binary(voice) do
    {:ok, profile} = CarrierProfile.for_engine(engine)

    block =
      snapshot
      |> block()
      |> Keyword.merge(engine: engine, voice: voice)
      |> put_voice(profile)

    put_block(snapshot, block)
  end

  defp block(snapshot), do: snapshot |> Map.get(:fermix_core, []) |> Keyword.get(:phone_calls, [])

  defp put_block(snapshot, block) do
    core = Map.get(snapshot, :fermix_core, [])
    Map.put(snapshot, :fermix_core, Keyword.put(core, :phone_calls, block))
  end

  # An engine switch carries the voice it owns with it, as Talk to Fermix's
  # does (`Setup.Wizard`'s `switch_realtime_engine/2`): it rewrites only what
  # the owner did not type, and an answered voice is merged on top. An engine
  # no profile is certified for is left for `PhoneCalls.Config.validate/1`
  # to refuse by name. A block that names none calls with the default engine.
  defp switch_engine(existing, nil), do: existing

  defp switch_engine(existing, engine) do
    from = Keyword.get(existing, :engine, %Config{}.engine)

    case CarrierProfile.for_engine(engine) do
      {:ok, profile} when engine != from -> put_voice(existing, profile)
      _same_or_unknown -> existing
    end
  end

  # A voice the new engine also has is kept; one it lacks lands on its
  # default, the one value its catalog always opens with.
  defp put_voice(existing, profile) do
    if Keyword.get(existing, :voice) in Config.voices(profile),
      do: existing,
      else: Keyword.put(existing, :voice, Config.default_voice(profile))
  end

  defp check(block) do
    case Config.validate(block) do
      {:ok, _config} ->
        :ok

      {:error, [{key, reason} | _rest]} ->
        {:error, {:invalid_value, row_key(key), refusal(key, reason)}}
    end
  end

  defp row_key(key), do: @prefix <> to_string(key)

  # Each reason `Config.validate/1` can give, in the owner's words. A reason
  # with no sentence here raises rather than reaching the owner as a code.
  defp refusal(_key, reason) when reason in [:not_a_string, :invalid_utf8],
    do: @plain_text_sentence

  defp refusal(:engine, :unknown_engine), do: @engine_sentence
  defp refusal(:voice, :unknown_voice), do: @voice_sentence
  defp refusal(:enabled, :not_boolean), do: @switch_sentence
  defp refusal(:sip_password, reason), do: PhoneCallFacts.password_sentence(reason)
  defp refusal(key, reason), do: @refusals |> Map.fetch!(key) |> Map.fetch!(reason)

  @doc "Every refusal sentence the section's write can answer, for the copy gate."
  @spec refusal_sentences() :: [String.t(), ...]
  def refusal_sentences do
    [@plain_text_sentence, @engine_sentence, @voice_sentence, @switch_sentence] ++
      Enum.flat_map(@refusals, fn {_key, by_reason} -> Map.values(by_reason) end)
  end
end
