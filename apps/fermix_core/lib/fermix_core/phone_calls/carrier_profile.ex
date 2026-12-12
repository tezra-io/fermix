defmodule FermixCore.PhoneCalls.CarrierProfile do
  @moduledoc """
  The carrier configurations phone calls are certified for (M94 §3), each one
  profile: the owner's own Telnyx credential connection and the voice engine
  that calls through it. Every admitted call records the id of the profile it
  runs on (`carrier_profile` on its row), and everything that call does
  afterwards reads that profile, never the settings of the moment.

  Every value of a profile is a constant of its certification, never a
  setting: the voice engine and the model, the transport the call's worker
  reaches it through (`PhoneCalls.CallTransport`), the engine's and its
  vendor's names, the provider whose API key the call authenticates with, the
  prompt policy its telephone instructions follow (`PhoneCalls.Prompt`), who
  is the telephone on the call (`telephone`: `:vendor`, the voice's vendor,
  which places the call through the connection, holds it and ends it when
  asked, or `:fermix`, Fermix itself through its phone helper, the carrier
  answering it directly), and the provider's own limits on a call's life, the
  only bound on a call once Fermix is gone, which the slot an unresolved call
  holds is built on (`PhoneCalls.Limits.slot_hold_ms/1`). How a call is said
  follows from these facts (`PhoneCalls.Report`).

  Each certified profile is one voice engine's, so the section's `engine`
  setting chooses it (`for_engine/1`, through `PhoneCalls.Config.profile/1`).

  The model is pinned, not followed: a call runs on the model its profile was
  certified with, so a newer model reaches phone calls only through a change
  here. It must be one the profile's engine ships, which compilation checks
  against `Realtime.Config`, the engines' one model and voice catalog.

  `telnyx_credential_v1` is GPT-Live dialing out through the connection:
  OpenAI rings it out and stops a call still ringing at 3 minutes, and a
  connected call at 2 hours, whether or not Fermix runs. It is the default.

  `telnyx_credential_grok_v1` is Grok (SpaceXAI's voice, `grok-voice-3.0`),
  with Fermix itself the telephone: the phone helper places the call over
  the connection and carries its audio (`Grok.Transport`). xAI never holds
  the call, so how long one can outlive Fermix is the carrier's alone: a
  request still unanswered that the carrier gives up on, and a connected
  call it ends once no audio arrives. Telnyx publishes neither number. The 3
  minutes for one still ringing are the SIP standard's bound on a proxy's
  unanswered request, and the 10 minutes for a connected call a guess: both
  are unmeasured placeholders, to be set from a real call's measurements.
  A section whose `engine` is `xai_realtime` runs on it.

  The connection's credential is the owner's, typed once and shared by every
  profile, so its rule (`check_credential/2`) lives here: what the settings
  may save and what an engine may send are one rule. So does where the
  carrier takes a call request (`signalling_address/0`), a fact of the
  certified carrier and never a setting: the owner types the connection's
  username and password, never a host, so that password is only ever
  presented to Telnyx.
  """

  alias FermixCore.Realtime.Config, as: RealtimeConfig

  @minute 60 * 1000
  @hour 60 * @minute

  @enforce_keys [
    :id,
    :voice_engine,
    :model,
    :transport,
    :engine_name,
    :vendor_name,
    :api_key_provider,
    :prompt_policy,
    :telephone,
    :provider_ringing_limit_ms,
    :provider_connected_limit_ms
  ]
  defstruct @enforce_keys

  @typedoc "Who is the telephone on a call: the voice's vendor, or Fermix itself."
  @type telephone :: :vendor | :fermix

  @type t :: %__MODULE__{
          id: String.t(),
          voice_engine: String.t(),
          model: String.t(),
          transport: module(),
          engine_name: String.t(),
          vendor_name: String.t(),
          api_key_provider: atom(),
          prompt_policy: String.t(),
          telephone: telephone(),
          provider_ringing_limit_ms: pos_integer(),
          provider_connected_limit_ms: pos_integer()
        }

  # Each certified profile, the first the one a section that names none runs
  # on. `voice_engine` is the `Realtime.Config` engine whose catalog holds the
  # model and the voices.
  @profiles [
    %{
      id: "telnyx_credential_v1",
      voice_engine: "openai_live",
      model: "gpt-live-1",
      transport: FermixCore.PhoneCalls.OpenAILive.Transport,
      engine_name: "GPT-Live",
      vendor_name: "OpenAI",
      api_key_provider: :openai,
      prompt_policy: "gpt-live.1",
      telephone: :vendor,
      provider_ringing_limit_ms: 3 * @minute,
      provider_connected_limit_ms: 2 * @hour
    },
    %{
      id: "telnyx_credential_grok_v1",
      voice_engine: "xai_realtime",
      model: "grok-voice-3.0",
      transport: FermixCore.PhoneCalls.Grok.Transport,
      engine_name: "Grok",
      vendor_name: "SpaceXAI",
      api_key_provider: :xai,
      prompt_policy: "grok.1",
      telephone: :fermix,
      # Unmeasured placeholders (the module doc): set them from a real call.
      provider_ringing_limit_ms: 3 * @minute,
      provider_connected_limit_ms: 10 * @minute
    }
  ]

  for %{id: id, voice_engine: engine, model: model} <- @profiles,
      model not in RealtimeConfig.valid_models(engine) do
    raise CompileError,
      description: "CarrierProfile #{id}: #{model} is not a model the #{engine} engine ships"
  end

  # The section chooses a profile by its engine, so no engine is certified twice.
  @engines Enum.map(@profiles, & &1.voice_engine)
  if @engines != Enum.uniq(@engines) do
    raise CompileError,
      description: "CarrierProfile: an engine is certified twice: #{inspect(@engines)}"
  end

  # Telnyx's SIP signalling over TLS: it signs TLS for `sip.telnyx.com`, on
  # port 5061.
  @signalling_address %{host: "sip.telnyx.com", port: 5061}

  # A SIP digest credential's bounds, as OpenAI's create reference sets them:
  # a username of at most 256 bytes, a password of at most 4096, neither
  # carrying CR, LF or NUL.
  @max_username_bytes 256
  @max_password_bytes 4_096

  @doc "Every certified profile."
  @spec all() :: [t(), ...]
  def all, do: Enum.map(@profiles, &struct!(__MODULE__, &1))

  @doc "The profile `id` names, or `:error` for an id this engine does not know."
  @spec fetch(term()) :: {:ok, t()} | :error
  def fetch(id) do
    case Enum.find(all(), &(&1.id == id)) do
      %__MODULE__{} = profile -> {:ok, profile}
      nil -> :error
    end
  end

  @doc "The profile `id` names. Raises for an id this engine does not know."
  @spec fetch!(String.t()) :: t()
  def fetch!(id) when is_binary(id) do
    case fetch(id) do
      {:ok, profile} -> profile
      :error -> raise ArgumentError, "no certified carrier profile is named #{inspect(id)}"
    end
  end

  @doc "The profile a phone-call section that names no engine runs on."
  @spec default() :: t()
  def default, do: hd(all())

  @doc "The voice engines a phone-call section may choose, the default's first."
  @spec engines() :: [String.t(), ...]
  def engines, do: @engines

  @doc """
  The certified profile of the voice engine `engine` (a `Realtime.Config`
  engine), or `:error` for an engine no profile is certified for.
  """
  @spec for_engine(term()) :: {:ok, t()} | :error
  def for_engine(engine) do
    case Enum.find(all(), &(&1.voice_engine == engine)) do
      %__MODULE__{} = profile -> {:ok, profile}
      nil -> :error
    end
  end

  @doc """
  Where the certified carrier takes a call request: Telnyx's SIP signalling,
  over TLS, at `host` and `port`. Each engine writes it in its own form: the
  one that dials through a vendor names it as the vendor's create request
  takes a trunk, the one that dials itself connects to it.
  """
  @spec signalling_address() :: %{host: String.t(), port: pos_integer()}
  def signalling_address, do: @signalling_address

  @doc """
  The rule for the connection's credential: 1 to #{@max_username_bytes}
  bytes for the `username`, 1 to #{@max_password_bytes} for the `password`,
  none of CR, LF or NUL. `:ok`, or why not: `:empty`, `:too_long`,
  `:control_characters`, `:not_a_string`. Pure and explicit, so the
  settings' check (`PhoneCalls.Config`) and every engine's request are one
  rule.
  """
  @spec check_credential(:username | :password, term()) ::
          :ok | {:error, :empty | :too_long | :control_characters | :not_a_string}
  def check_credential(kind, value) when kind in [:username, :password] do
    max = if kind == :username, do: @max_username_bytes, else: @max_password_bytes

    cond do
      not is_binary(value) -> {:error, :not_a_string}
      value == "" -> {:error, :empty}
      byte_size(value) > max -> {:error, :too_long}
      String.contains?(value, ["\r", "\n", <<0>>]) -> {:error, :control_characters}
      true -> :ok
    end
  end
end
