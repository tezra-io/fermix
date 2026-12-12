defmodule FermixCore.PhoneCalls.Readiness do
  @moduledoc """
  Whether this engine can place a phone call now (M94 §12, "Phone requested
  on, but its key/trunk is missing"; M108 §09): `:disabled` when the owner has
  phone calls off, `:ready`, or `{:needs_setup, reasons}` naming each missing
  requirement, with one sentence for the owner per reason (`sentence/1`).

  The requirements are a certified profile's (`CarrierProfile`): the
  section's own (`Config.profile/1`) for admission and the settings status,
  and the call's row's for the worker's check at dispatch, so a call is
  judged by the engine it was admitted on, never by the setting of the
  moment. What every profile needs: this engine the primary, durable memory
  on, the caller number, the connection's username and password, and the
  backend a call's turns run on. What is a profile's own:

    * its provider's API key (`api_key_provider`), missing or stored but
      unsendable: the OpenAI key for GPT-Live, the SpaceXAI key for Grok.
      Neither stands in for the other, and a ChatGPT or SpaceXAI sign-in
      places no call;
    * its transport's route around the network proxy
      (`CallTransport.route/1`), the check the call's create makes before it
      sends: GPT-Live's live control connection to OpenAI, Grok's voice
      socket to SpaceXAI, its signalling to Telnyx and its STUN server, none
      of which a proxy can carry. Its refusal is named for the provider whose
      connection it is;
    * the phone helper its transport's calls run on
      (`CallTransport.phone_helper?/1`): Grok's, which a build that carries
      none lacks; GPT-Live's calls run on none.

  `decide/1` is the decision, over explicit inputs, the profile among them.
  `current/1` gathers those inputs from where they live: the section
  (`Config.get/0`) and its profile, the profile's API key and the trunk
  password (`Config.api_key/1`, `Config.sip_password/1`, the same reads the
  call's I/O boundary makes), the role this engine booted in
  (`Home.Role.booted/0`: only the primary dials), whether durable memory is
  on (`Memory.Config.enabled?/0`: a call's record lives in `memory.db`), the
  profile's transport's two answers, and whether the engine has the backend
  a call's turns run on (`PhoneCalls.Delegate.configured/0`, the module the
  composition root hands every call's worker: without one a call could
  neither press a key nor end through a backend turn). Each can be handed in
  instead, for a test.

  The transport's two answers are judged in the world the call runs in: the
  wiring the composition root decided once and handed the phone-call
  subtree (`FermixCore.Application.phone_calls_opts/1`), which every caller
  hands in as `:transport_opts`. The worker hands its own, the Manager the
  one it hands its workers, and every reader outside the subtree asks the
  Manager for it (`Manager.transport_opts/1`). A process in which no
  phone-call subtree runs has none (`:none`): no call of its could run, so
  no transport is judged there, and the role says why it cannot call. With
  neither the wiring nor both answers handed, `current/1` raises rather than
  judge some other world.

  Readiness says nothing about a call in progress or an unresolved one; the
  call's own state does.

  A stored key that no request could carry (a key saved with a trailing line
  break, say) is its own reason, decided by the transports' one rule
  (`CallTransport.sendable_api_key?/1`), so it is found before any attempt
  rather than when every call ends unsent. A missing key is only missing. The
  trunk's username and password need no such reason: `Config` refuses, on
  every read and write, any value the transport could not send.
  """

  alias FermixCore.Home.Role
  alias FermixCore.Memory.Config, as: MemoryConfig
  alias FermixCore.PhoneCalls.CallTransport
  alias FermixCore.PhoneCalls.CarrierProfile
  alias FermixCore.PhoneCalls.Config
  alias FermixCore.PhoneCalls.Delegate

  @reasons [
    :not_primary,
    :durable_memory_off,
    :openai_api_key_missing,
    :openai_api_key_unsendable,
    :xai_api_key_missing,
    :xai_api_key_unsendable,
    :caller_number_missing,
    :sip_username_missing,
    :sip_password_missing,
    :egress_proxy_unsupported,
    :xai_egress_proxy_unsupported,
    :phone_helper_missing,
    :call_backend_missing
  ]

  # The reasons that are a profile's own, by the provider it authenticates
  # with: its key missing, its key stored but unsendable, and the proxy
  # refusing what its transport dials. A profile never meets another
  # provider's.
  @provider_reasons %{
    openai: %{
      key_missing: :openai_api_key_missing,
      key_unsendable: :openai_api_key_unsendable,
      route: :egress_proxy_unsupported
    },
    xai: %{
      key_missing: :xai_api_key_missing,
      key_unsendable: :xai_api_key_unsendable,
      route: :xai_egress_proxy_unsupported
    }
  }
  @owned_reasons @provider_reasons |> Map.values() |> Enum.flat_map(&Map.values/1)

  for %{id: id, api_key_provider: provider} <- CarrierProfile.all(),
      not Map.has_key?(@provider_reasons, provider) do
    raise CompileError,
      description: "Readiness: profile #{id}'s provider #{provider} has no reasons"
  end

  @current_opts [
    :config,
    :profile,
    :api_key?,
    :api_key_unsendable?,
    :sip_password?,
    :primary?,
    :durable_memory?,
    :route?,
    :phone_helper?,
    :call_backend?,
    :transport_opts
  ]

  @type reason ::
          :not_primary
          | :durable_memory_off
          | :openai_api_key_missing
          | :openai_api_key_unsendable
          | :xai_api_key_missing
          | :xai_api_key_unsendable
          | :caller_number_missing
          | :sip_username_missing
          | :sip_password_missing
          | :egress_proxy_unsupported
          | :xai_egress_proxy_unsupported
          | :phone_helper_missing
          | :call_backend_missing

  @type status :: :disabled | :ready | {:needs_setup, [reason(), ...]}

  @typedoc """
  The decision's inputs. `api_key?`, `api_key_unsendable?`, `route?` and
  `phone_helper?` are `profile`'s: its provider's key, its transport's route
  and its transport's helper.
  """
  @type inputs :: %{
          required(:config) => Config.t(),
          required(:profile) => CarrierProfile.t(),
          required(:api_key?) => boolean(),
          required(:api_key_unsendable?) => boolean(),
          required(:sip_password?) => boolean(),
          required(:primary?) => boolean(),
          required(:durable_memory?) => boolean(),
          required(:route?) => boolean(),
          required(:phone_helper?) => boolean(),
          required(:call_backend?) => boolean()
        }

  @doc "Every reason, in the order `decide/1` lists them."
  @spec reasons() :: [reason(), ...]
  def reasons, do: @reasons

  @doc "Readiness over explicit inputs, on the profile they name."
  @spec decide(inputs()) :: status()
  def decide(%{config: %Config{enabled: false}}), do: :disabled

  def decide(
        %{
          config: %Config{enabled: true} = config,
          profile: %CarrierProfile{},
          api_key?: key?,
          api_key_unsendable?: unsendable?,
          sip_password?: password?,
          primary?: primary?,
          durable_memory?: memory?,
          route?: route?,
          phone_helper?: helper?,
          call_backend?: backend?
        } = inputs
      )
      when is_boolean(key?) and is_boolean(unsendable?) and is_boolean(password?) and
             is_boolean(primary?) and is_boolean(memory?) and is_boolean(route?) and
             is_boolean(helper?) and is_boolean(backend?) do
    missing = Enum.filter(@reasons, &missing?(&1, config, inputs))
    if missing == [], do: :ready, else: {:needs_setup, missing}
  end

  @doc """
  Readiness of the running engine. Any input `decide/1` takes may be given in
  `opts` (`:config`, `:profile`, `:api_key?`, `:api_key_unsendable?`,
  `:sip_password?`, `:primary?`, `:durable_memory?`, `:route?`,
  `:phone_helper?`, `:call_backend?`); each one absent is read from its
  source. The profile is the section's unless handed in (a call's worker
  hands its row's). The route and the helper are the profile's transport's
  over `opts[:transport_opts]`, the wiring the call runs with (the module
  doc), or `:none` where no phone-call subtree runs, which judges neither;
  with neither answer handed and no wiring, it raises. Any other option
  raises.
  """
  @spec current(keyword()) :: status()
  def current(opts) when is_list(opts) do
    opts = Keyword.validate!(opts, @current_opts)
    config = Keyword.get_lazy(opts, :config, &Config.get/0)
    profile = Keyword.get_lazy(opts, :profile, fn -> Config.profile(config) end)
    transport = fn -> wiring!(opts) end

    decide(%{
      config: config,
      profile: profile,
      api_key?: Keyword.get_lazy(opts, :api_key?, fn -> api_key?(profile) end),
      api_key_unsendable?:
        Keyword.get_lazy(opts, :api_key_unsendable?, fn -> api_key_unsendable?(profile) end),
      sip_password?: Keyword.get_lazy(opts, :sip_password?, fn -> sip_password?(config) end),
      primary?: Keyword.get_lazy(opts, :primary?, &primary?/0),
      durable_memory?: Keyword.get_lazy(opts, :durable_memory?, &MemoryConfig.enabled?/0),
      route?: Keyword.get_lazy(opts, :route?, fn -> route?(profile, transport.()) end),
      phone_helper?:
        Keyword.get_lazy(opts, :phone_helper?, fn -> phone_helper?(profile, transport.()) end),
      call_backend?: Keyword.get_lazy(opts, :call_backend?, &call_backend?/0)
    })
  end

  @doc "The owner's sentence for one reason."
  @spec sentence(reason()) :: String.t()
  def sentence(:not_primary),
    do:
      "Phone calls are placed by the computer this home runs on, and this computer only " <>
        "connects to it."

  def sentence(:durable_memory_off),
    do: "Phone calls keep each call's record in Fermix's memory, which is turned off."

  def sentence(:openai_api_key_missing),
    do:
      "Phone calls need an OpenAI API key; a SpaceXAI key or a ChatGPT sign-in does not place " <>
        "a GPT-Live call."

  def sentence(:openai_api_key_unsendable),
    do:
      "The stored OpenAI API key cannot be sent as it is, because it holds a space, a line " <>
        "break or another character a request cannot carry; enter the key again."

  def sentence(:xai_api_key_missing),
    do:
      "Phone calls with Grok need a SpaceXAI API key; an OpenAI key or a SpaceXAI sign-in " <>
        "does not place a Grok call."

  def sentence(:xai_api_key_unsendable),
    do:
      "The stored SpaceXAI API key cannot be sent as it is, because it holds a space, a line " <>
        "break or another character a request cannot carry; enter the key again."

  def sentence(:caller_number_missing),
    do: "Phone calls need the Telnyx number they call from."

  def sentence(:sip_username_missing),
    do: "Phone calls need the username of the Telnyx connection they call through."

  def sentence(:sip_password_missing),
    do: "Phone calls need the password of the Telnyx connection they call through."

  def sentence(:egress_proxy_unsupported),
    do:
      "Phone calls keep a live connection to OpenAI that the network proxy cannot carry; " <>
        "let OpenAI's API bypass the proxy to place calls."

  def sentence(:xai_egress_proxy_unsupported),
    do:
      "Phone calls with Grok keep live connections to SpaceXAI and to Telnyx that the network " <>
        "proxy cannot carry; let SpaceXAI's API and Telnyx bypass the proxy to place calls."

  def sentence(:phone_helper_missing),
    do:
      "Phone calls with Grok need the phone helper, which this install of Fermix does not " <>
        "carry; call with GPT-Live, or update to a Fermix that carries the helper."

  def sentence(:call_backend_missing),
    do:
      "Phone calls need Fermix's backend for calls, which this engine was started " <>
        "without, so a call could neither press a key nor hang up."

  # A reason that is a provider's is met only on a profile of that provider.
  defp missing?(reason, _config, %{profile: profile} = inputs) when reason in @owned_reasons do
    own = Map.fetch!(@provider_reasons, profile.api_key_provider)

    cond do
      reason == own.key_missing -> not inputs.api_key?
      reason == own.key_unsendable -> inputs.api_key? and inputs.api_key_unsendable?
      reason == own.route -> not inputs.route?
      true -> false
    end
  end

  defp missing?(:not_primary, _config, inputs), do: not inputs.primary?
  defp missing?(:durable_memory_off, _config, inputs), do: not inputs.durable_memory?
  defp missing?(:caller_number_missing, config, _inputs), do: is_nil(config.caller_number)
  defp missing?(:sip_username_missing, config, _inputs), do: is_nil(config.sip_username)
  defp missing?(:sip_password_missing, _config, inputs), do: not inputs.sip_password?
  defp missing?(:phone_helper_missing, _config, inputs), do: not inputs.phone_helper?
  defp missing?(:call_backend_missing, _config, inputs), do: not inputs.call_backend?

  defp api_key?(profile), do: match?({:ok, _key}, Config.api_key(profile))

  # A stored key the transport would refuse; no key is not this reason.
  defp api_key_unsendable?(profile) do
    case Config.api_key(profile) do
      {:ok, key} -> not CallTransport.sendable_api_key?(key)
      {:error, missing} when missing in [:openai_api_key_missing, :xai_api_key_missing] -> false
    end
  end

  defp sip_password?(config), do: match?({:ok, _password}, Config.sip_password(config))

  defp wiring!(opts) do
    case Keyword.fetch(opts, :transport_opts) do
      {:ok, wiring} when is_list(wiring) or wiring == :none ->
        wiring

      _absent ->
        raise ArgumentError,
              "phone-call readiness needs the wiring the call runs with (:transport_opts, " <>
                "Manager.transport_opts/1) to judge its transport"
    end
  end

  # Only the proxy's refusal is this reason: an origin the build refuses is
  # the create's own error, in its own words. Where no subtree runs, no
  # route is judged.
  defp route?(_profile, :none), do: true

  defp route?(profile, wiring) do
    not match?(
      {:error, {:not_sent, :proxy_unsupported_transport}},
      profile.transport.route(wiring)
    )
  end

  defp phone_helper?(_profile, :none), do: true
  defp phone_helper?(profile, wiring), do: profile.transport.phone_helper?(wiring)

  # The backend a call's turns run on, as the composition root wires it.
  defp call_backend?, do: match?({:ok, _module}, Delegate.configured())

  # A process that booted no engine (a tree-less CLI verb) is no primary.
  defp primary?, do: match?(%{role: :primary}, Role.booted())
end
