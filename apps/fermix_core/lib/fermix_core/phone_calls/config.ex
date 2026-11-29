defmodule FermixCore.PhoneCalls.Config do
  @moduledoc """
  `[fermix_core.phone_calls]`, the owner's phone-call settings (M94 §12,
  decision D5): whether Fermix may place calls, the voice that speaks on them,
  the owner's caller number, and the username and password of the owner's
  Telnyx trunk connection. Everything else a call needs is a constant: the
  carrier, the engine and the model are the profile's (`CarrierProfile`, the
  one a section chooses is `profile/1`'s), every bound and retention period is
  `Limits`'.

  The section is the home's, in `config.toml`, never a computer's. It is its
  own: nothing here reads `[fermix_core.realtime]`, so the voice the owner talks
  to and the voice that calls a business are chosen apart. The phone voice is
  validated against the one catalog of the profile's engine's voices
  (`Realtime.Config.valid_voices/1`, `voices/1`), never a copy of it.

  `sip_password` is a secret (`Setup.SecretPaths`, `:phone_calls_sip_password`):
  the file holds its store's sentinel, and application environment the value
  resolved out of that store at boot, or the sentinel when the store could not
  be read. `sip_password/1` and the profile's API key (`credentials/2`: for
  GPT-Live `openai_api_key/0`, for Grok `xai_api_key/0`) are the credential
  reads, shared by readiness and by the call's I/O boundary. Each engine
  reuses its provider's own key, and neither stands in for the other.

  The settings file's loader runs `normalize/1` (which raises naming the
  section, each key and why) and the persist path writes `to_keyword/1`, its
  inverse, which writes only what is set: the default section renders nothing.
  `validate/1` is the same check returning every problem, for a caller that
  answers rather than raises.
  """

  alias FermixCore.Config, as: CoreConfig
  alias FermixCore.PhoneCalls.CarrierProfile
  alias FermixCore.PhoneCalls.UsNumbers
  alias FermixCore.Realtime.Config, as: RealtimeConfig
  alias FermixCore.Setup.SecretWriter

  @section "config.toml [fermix_core.phone_calls]"
  @config_keys [:enabled, :voice, :caller_number, :sip_username, :sip_password]
  @key_names Enum.map(@config_keys, &Atom.to_string/1)
  # The section names no profile, so its voice is the default profile's.
  @default_voice RealtimeConfig.default_voice(CarrierProfile.default().voice_engine)

  @derive {Inspect, except: [:sip_password]}
  defstruct enabled: false,
            voice: @default_voice,
            caller_number: nil,
            sip_username: nil,
            sip_password: nil

  @type t :: %__MODULE__{
          enabled: boolean(),
          voice: String.t(),
          caller_number: String.t() | nil,
          sip_username: String.t() | nil,
          sip_password: String.t() | nil
        }

  @type reason ::
          :not_boolean
          | :not_a_string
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

  @doc "The voices a call of `profile` may speak in: its engine's catalog."
  @spec voices(CarrierProfile.t()) :: [String.t(), ...]
  def voices(%CarrierProfile{voice_engine: engine}), do: RealtimeConfig.valid_voices(engine)

  @doc "The voice an unset `voice` is on a call of `profile`."
  @spec default_voice(CarrierProfile.t()) :: String.t()
  def default_voice(%CarrierProfile{voice_engine: engine}),
    do: RealtimeConfig.default_voice(engine)

  @doc """
  The certified profile a call admitted under `config` runs on. The section
  names none, so it is `CarrierProfile.default/0`.
  """
  @spec profile(t()) :: CarrierProfile.t()
  def profile(%__MODULE__{}), do: CarrierProfile.default()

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
    entries = Enum.map(raw, fn {key, value} -> {key_name(key), value} end)
    unknown = for {key, _value} <- entries, key not in @key_names, do: {key, :unknown_key}

    {fields, problems} =
      Enum.reduce(@config_keys, {%{}, []}, fn key, {fields, problems} ->
        case field(key, lookup(entries, key)) do
          {:ok, value} -> {Map.put(fields, key, value), problems}
          {:error, reason} -> {fields, [{key, reason} | problems]}
        end
      end)

    case Enum.reverse(problems) ++ unknown do
      [] -> {:ok, struct!(__MODULE__, fields)}
      all -> {:error, all}
    end
  end

  @doc "The section from a raw block. Raises naming the section, each key and why."
  @spec normalize(nil | map() | keyword()) :: t()
  def normalize(raw) when is_nil(raw) or is_map(raw) or is_list(raw) do
    case validate(raw) do
      {:ok, config} -> config
      {:error, problems} -> raise ArgumentError, message(problems)
    end
  end

  @doc """
  The inverse of `normalize/1`, as the persist path writes it: each key that is
  set, in `config_keys/0` order. `enabled` is written only when on and `voice`
  only when not the default, so a section nobody set renders nothing and an
  unchosen voice follows the default.
  """
  @spec to_keyword(t()) :: keyword()
  def to_keyword(%__MODULE__{} = config) do
    [
      enabled: if(config.enabled, do: true),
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
  def credentials(%__MODULE__{} = config, %CarrierProfile{api_key_provider: provider}) do
    with {:ok, api_key} <- api_key(provider),
         {:ok, username} <- sip_username(config),
         {:ok, password} <- sip_password(config) do
      {:ok, %{api_key: api_key, sip_username: username, sip_password: password}}
    end
  end

  # The API key slot a profile authenticates with.
  defp api_key(:openai), do: openai_api_key()
  defp api_key(:xai), do: xai_api_key()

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

  defp field(:enabled, nil), do: {:ok, false}
  defp field(:enabled, value) when is_boolean(value), do: {:ok, value}
  defp field(:enabled, _value), do: {:error, :not_boolean}

  defp field(:voice, nil), do: {:ok, @default_voice}
  defp field(:voice, value) when not is_binary(value), do: {:error, :not_a_string}

  defp field(:voice, value),
    do: if(value in section_voices(), do: {:ok, value}, else: unknown_voice())

  defp field(:caller_number, value), do: optional(value, &caller_number/1)
  defp field(:sip_username, value), do: optional(value, &username/1)
  defp field(:sip_password, value), do: optional(value, &password/1)

  defp unknown_voice, do: {:error, :unknown_voice}

  # The section names no profile, so its voices are the default profile's.
  defp section_voices, do: voices(CarrierProfile.default())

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

  defp message(problems) do
    "#{@section} is invalid: " <> Enum.map_join(problems, "; ", &problem_text/1) <> "."
  end

  defp problem_text({key, reason}), do: "#{key} #{describe(reason)}"

  defp describe(:not_boolean), do: "must be true or false"
  defp describe(:not_a_string), do: "must be a string"
  defp describe(:unknown_voice), do: "must be one of #{Enum.join(section_voices(), ", ")}"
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
