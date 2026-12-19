defmodule FermixCore.PhoneCalls.Config do
  @moduledoc """
  `[fermix_core.phone_calls]`, the owner's phone-call settings (M94 §12,
  decision D5; M108 §09): whether Fermix may place calls, the voice engine
  that calls (`engine`: `openai_live`, GPT-Live, the default, or
  `xai_realtime`, Grok), the voice that speaks on them, the owner's caller
  number, and the username and password of the owner's Telnyx trunk
  connection, which both engines share. Everything else a call needs is a
  constant: the carrier, the model and the transport are the certified
  profile of the chosen engine's (`CarrierProfile`, `profile/1`), every bound
  and retention period is `Limits`'.

  The section is the home's, in `config.toml`, never a computer's. It is its
  own: nothing here reads `[fermix_core.realtime]`, so the voice the owner talks
  to and the voice that calls a business are chosen apart, on either engine.
  The phone voice is the chosen engine's, validated against that engine's one
  catalog (`Realtime.Config.valid_voices/1`, `voices/1`), never a copy of it,
  and an unset voice is that engine's default (`default_voice/1`). A voice of
  another engine's is refused, as `[fermix_core.realtime]` refuses one: what
  becomes of a saved voice when the engine changes is the section's writer's
  (`Management.Settings.PhoneCalls.save/1`).

  `sip_password` is a secret (`Setup.SecretPaths`, `:phone_calls_sip_password`):
  the file holds its store's sentinel, and application environment the value
  resolved out of that store at boot, or the sentinel when the store could not
  be read. `sip_password/1` and the profile's API key (`api_key/1`: for
  GPT-Live `openai_api_key/0`, for Grok `xai_api_key/0`) are the credential
  reads, shared by readiness and by the call's I/O boundary (`credentials/2`).
  Each engine reuses its provider's own key, and neither stands in for the
  other.

  The settings file's loader runs `normalize/1` (which raises naming the
  section, each key and why) and the persist path writes `to_keyword/1`, its
  inverse, which writes only what is set: the default section renders nothing,
  a home that never chose an engine writes none, and a voice is written only
  when it is not its engine's default. `validate/1` is the same check
  returning every problem, for a caller that answers rather than raises.
  """

  alias FermixCore.Config, as: CoreConfig
  alias FermixCore.PhoneCalls.CarrierProfile
  alias FermixCore.PhoneCalls.UsNumbers
  alias FermixCore.Realtime.Config, as: RealtimeConfig
  alias FermixCore.Setup.SecretWriter
  alias FermixCore.Setup.SettingsGeneration

  @section "config.toml [fermix_core.phone_calls]"
  @config_keys [:enabled, :engine, :voice, :caller_number, :sip_username, :sip_password]
  @key_names Enum.map(@config_keys, &Atom.to_string/1)
  # A section that names no engine calls with the default profile's, in its
  # default voice.
  @default_engine CarrierProfile.default().voice_engine
  @default_voice RealtimeConfig.default_voice(@default_engine)

  @derive {Inspect, except: [:sip_password]}
  defstruct enabled: false,
            engine: @default_engine,
            voice: @default_voice,
            caller_number: nil,
            sip_username: nil,
            sip_password: nil

  @type t :: %__MODULE__{
          enabled: boolean(),
          engine: String.t(),
          voice: String.t(),
          caller_number: String.t() | nil,
          sip_username: String.t() | nil,
          sip_password: String.t() | nil
        }

  @type reason ::
          :not_boolean
          | :not_a_string
          | :unknown_engine
          | :unknown_voice
          | :too_long
          | :control_characters
          | :invalid_utf8
          | :unknown_key
          | UsNumbers.reason()

  @type problem :: {atom() | String.t(), reason()}

  @doc "The section's keys, in the order `to_keyword/1` writes them."
  @spec config_keys() :: [atom(), ...]
  def config_keys, do: @config_keys

  @doc """
  The guards on the section's values (`Setup.ConfigStore.settings_guards/0`):
  the engine and the voice checked against it, one group, so a newer file's
  engine or voice this build refuses withholds both, and the section runs
  with `enabled = false`: no call is answered on an engine the file did not
  choose.
  """
  @spec settings_guards() :: %{String.t() => [SettingsGeneration.guard()]}
  def settings_guards do
    engines = CarrierProfile.engines()
    voices = Map.new(engines, &{&1, {:exact, RealtimeConfig.valid_voices(&1)}})

    %{
      "fermix_core.phone_calls" => [
        {["engine", "voice"],
         %{"engine" => {:exact, engines}, "voice" => {:by, "engine", @default_engine, voices}},
         %{"enabled" => false}}
      ]
    }
  end

  @doc "The voices a call of `profile` may speak in: its engine's catalog."
  @spec voices(CarrierProfile.t()) :: [String.t(), ...]
  def voices(%CarrierProfile{voice_engine: engine}), do: RealtimeConfig.valid_voices(engine)

  @doc "The voice an unset `voice` is on a call of `profile`."
  @spec default_voice(CarrierProfile.t()) :: String.t()
  def default_voice(%CarrierProfile{voice_engine: engine}),
    do: RealtimeConfig.default_voice(engine)

  @doc """
  The certified profile a call admitted under `config` runs on: its
  engine's (`CarrierProfile.for_engine/1`). Raises for an engine no profile
  is certified for, which no section `normalize/1` builds holds.
  """
  @spec profile(t()) :: CarrierProfile.t()
  def profile(%__MODULE__{engine: engine}) do
    case CarrierProfile.for_engine(engine) do
      {:ok, profile} ->
        profile

      :error ->
        raise ArgumentError, "no certified phone-call profile has engine #{inspect(engine)}"
    end
  end

  @doc "The running section, from application environment."
  @spec get() :: t()
  def get, do: :fermix_core |> Application.get_env(:phone_calls, []) |> normalize()

  @doc "Whether the owner turned phone calls on. Not whether they are ready (`Readiness`)."
  @spec enabled?() :: boolean()
  def enabled?, do: get().enabled

  @doc "The section from a raw block, or every problem with it."
  @spec validate(nil | map() | keyword()) :: {:ok, t()} | {:error, [problem(), ...]}
  def validate(nil), do: validate([])

  def validate(raw) when is_map(raw) or is_list(raw) do
    case checked(raw) do
      {fields, []} -> {:ok, struct!(__MODULE__, fields)}
      {_fields, problems} -> {:error, problems}
    end
  end

  @doc "The section from a raw block. Raises naming the section, each key and why."
  @spec normalize(nil | map() | keyword()) :: t()
  def normalize(nil), do: normalize([])

  def normalize(raw) when is_map(raw) or is_list(raw) do
    case checked(raw) do
      {fields, []} -> struct!(__MODULE__, fields)
      {fields, problems} -> raise ArgumentError, message(problems, fields)
    end
  end

  @doc """
  The inverse of `normalize/1`, as the persist path writes it: each key that is
  set, in `config_keys/0` order. `enabled` is written only when on, `engine`
  only when not the default and `voice` only when not the chosen engine's
  default, so a section nobody set renders nothing and an unchosen voice
  follows its engine's default.
  """
  @spec to_keyword(t()) :: keyword()
  def to_keyword(%__MODULE__{} = config) do
    [
      enabled: if(config.enabled, do: true),
      engine: if(config.engine != @default_engine, do: config.engine),
      voice: if(config.voice != default_voice(profile(config)), do: config.voice),
      caller_number: config.caller_number,
      sip_username: config.sip_username,
      sip_password: config.sip_password
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
  end

  @doc """
  The credentials a call of `profile` needs for its I/O, resolved now: the
  API key of the profile's provider (`api_key_provider`) and the trunk
  connection's username and password, never kept. The first one missing is
  named in `PhoneCalls.Readiness`'s words, the one vocabulary for what a call
  lacks.
  """
  @spec credentials(t(), CarrierProfile.t()) ::
          {:ok, %{api_key: String.t(), sip_username: String.t(), sip_password: String.t()}}
          | {:error,
             :openai_api_key_missing
             | :xai_api_key_missing
             | :sip_username_missing
             | :sip_password_missing}
  def credentials(%__MODULE__{} = config, %CarrierProfile{} = profile) do
    with {:ok, api_key} <- api_key(profile),
         {:ok, username} <- sip_username(config),
         {:ok, password} <- sip_password(config) do
      {:ok, %{api_key: api_key, sip_username: username, sip_password: password}}
    end
  end

  @doc """
  The API key a call of `profile` authenticates with, resolved now: its
  provider's (`api_key_provider`), never another's. Missing, it is named in
  `PhoneCalls.Readiness`'s words.
  """
  @spec api_key(CarrierProfile.t()) ::
          {:ok, String.t()} | {:error, :openai_api_key_missing | :xai_api_key_missing}
  def api_key(%CarrierProfile{api_key_provider: :openai}), do: openai_api_key()
  def api_key(%CarrierProfile{api_key_provider: :xai}), do: xai_api_key()

  defp sip_username(%__MODULE__{sip_username: username})
       when is_binary(username) and username != "",
       do: {:ok, username}

  defp sip_username(%__MODULE__{}), do: {:error, :sip_username_missing}

  @doc "The trunk password, or `:sip_password_missing` when none is stored or it did not resolve."
  @spec sip_password(t()) :: {:ok, String.t()} | {:error, :sip_password_missing}
  def sip_password(%__MODULE__{sip_password: password}) do
    if is_binary(password) and password != "" and not SecretWriter.sentinel?(password),
      do: {:ok, password},
      else: {:error, :sip_password_missing}
  end

  @doc """
  The OpenAI Platform key GPT-Live calls authenticate with: the `openai`
  provider's, the existing `:openai_api_key` secret. An unresolved sentinel is
  no key.
  """
  @spec openai_api_key() :: {:ok, String.t()} | {:error, :openai_api_key_missing}
  def openai_api_key, do: provider_key(:openai, :openai_api_key_missing)

  @doc """
  The SpaceXAI key Grok calls authenticate with: the `xai` provider's, the
  existing `:xai_api_key` secret. An unresolved sentinel is no key.
  """
  @spec xai_api_key() :: {:ok, String.t()} | {:error, :xai_api_key_missing}
  def xai_api_key, do: provider_key(:xai, :xai_api_key_missing)

  defp provider_key(provider, missing) do
    case CoreConfig.provider_api_key(provider) do
      {:ok, key} -> if SecretWriter.sentinel?(key), do: {:error, missing}, else: {:ok, key}
      {:error, :not_configured} -> {:error, missing}
    end
  end

  # Every key's value and every problem with the section, the engine first:
  # the voice is checked against the engine's catalog, so it is judged only
  # once the engine is known. `fields` holds every value that passed.
  defp checked(raw) do
    entries = Enum.map(raw, fn {key, value} -> {key_name(key), value} end)
    unknown = for {key, _value} <- entries, key not in @key_names, do: {key, :unknown_key}
    engine = field(:engine, lookup(entries, :engine))

    {fields, problems} =
      Enum.reduce(@config_keys, {%{}, []}, fn key, {fields, problems} ->
        case check(key, lookup(entries, key), engine) do
          {:ok, value} -> {Map.put(fields, key, value), problems}
          {:error, reason} -> {fields, [{key, reason} | problems]}
        end
      end)

    {fields, Enum.reverse(problems) ++ unknown}
  end

  defp check(:engine, _value, engine), do: engine
  defp check(:voice, value, engine), do: voice(value, engine)
  defp check(key, value, _engine), do: field(key, value)

  defp field(:enabled, nil), do: {:ok, false}
  defp field(:enabled, value) when is_boolean(value), do: {:ok, value}
  defp field(:enabled, _value), do: {:error, :not_boolean}

  defp field(:engine, nil), do: {:ok, @default_engine}
  defp field(:engine, value) when not is_binary(value), do: {:error, :not_a_string}

  defp field(:engine, value),
    do: if(value in CarrierProfile.engines(), do: {:ok, value}, else: {:error, :unknown_engine})

  defp field(:caller_number, value), do: optional(value, &caller_number/1)
  defp field(:sip_username, value), do: optional(value, &username/1)
  defp field(:sip_password, value), do: optional(value, &password/1)

  # The chosen engine's voice, its default when unset. Under an engine the
  # section refuses, only the voice's type can be judged.
  defp voice(value, _engine) when not (is_nil(value) or is_binary(value)),
    do: {:error, :not_a_string}

  defp voice(value, {:error, _reason}), do: {:ok, value}
  defp voice(nil, {:ok, engine}), do: {:ok, RealtimeConfig.default_voice(engine)}

  defp voice(value, {:ok, engine}) do
    if value in RealtimeConfig.valid_voices(engine),
      do: {:ok, value},
      else: {:error, :unknown_voice}
  end

  # A blank optional value is unset, so a form that clears a field clears it.
  defp optional(nil, _check), do: {:ok, nil}
  defp optional(value, _check) when not is_binary(value), do: {:error, :not_a_string}

  defp optional(value, check) do
    cond do
      not String.valid?(value) -> {:error, :invalid_utf8}
      String.trim(value) == "" -> {:ok, nil}
      true -> check.(value)
    end
  end

  defp caller_number(value) do
    number = String.trim(value)

    case UsNumbers.classify(number) do
      :ok -> {:ok, number}
      {:error, reason} -> {:error, reason}
    end
  end

  defp username(value), do: credential(:username, String.trim(value))

  # Never trimmed: a password is the bytes the owner gave.
  defp password(value), do: credential(:password, value)

  # The connection's one credential rule, so a saved credential is one every
  # call can send (`CarrierProfile.check_credential/2`).
  defp credential(kind, value) do
    case CarrierProfile.check_credential(kind, value) do
      :ok -> {:ok, value}
      {:error, reason} -> {:error, reason}
    end
  end

  defp key_name(key) when is_atom(key), do: Atom.to_string(key)
  defp key_name(key) when is_binary(key), do: key
  defp key_name(key), do: inspect(key)

  defp lookup(entries, key) do
    case List.keyfind(entries, Atom.to_string(key), 0) do
      {_name, value} -> value
      nil -> nil
    end
  end

  # `fields` are the values that passed, the engine among them whenever a
  # voice is refused for it.
  defp message(problems, fields) do
    "#{@section} is invalid: " <>
      Enum.map_join(problems, "; ", &problem_text(&1, fields)) <> "."
  end

  defp problem_text({key, :unknown_voice}, %{engine: engine}),
    do: "#{key} must be one of #{Enum.join(RealtimeConfig.valid_voices(engine), ", ")}"

  defp problem_text({key, reason}, _fields), do: "#{key} #{describe(reason)}"

  defp describe(:not_boolean), do: "must be true or false"
  defp describe(:not_a_string), do: "must be a string"

  defp describe(:unknown_engine),
    do: "must be one of #{Enum.join(CarrierProfile.engines(), ", ")}"

  defp describe(:too_long), do: "is too long"
  defp describe(:control_characters), do: "must not contain a line break or NUL"
  defp describe(:invalid_utf8), do: "must be UTF-8 text"
  defp describe(:not_e164), do: "must be an E.164 number, a + and its digits"
  defp describe(:not_nanp_number), do: "is not a number the North American plan assigns"
  defp describe(:destination_not_us), do: "must be a number in a US state or DC"

  defp describe(:emergency_or_special_number),
    do: "must not be an emergency, service, toll-free or premium number"

  defp describe(:unknown_key),
    do: "is not a setting here; the section takes #{Enum.join(@key_names, ", ")}"
end
