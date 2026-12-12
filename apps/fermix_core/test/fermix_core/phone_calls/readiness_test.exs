defmodule FermixCore.PhoneCalls.ReadinessTest do
  # `decide/1` is pure. `current/1` reads its inputs from the running engine
  # unless a test hands them in; every test here hands in all of them except
  # the one it proves is read from the real source, which it sets and restores,
  # so the module runs alone.
  use ExUnit.Case, async: false

  alias FermixCore.Net.Egress
  alias FermixCore.PhoneCalls.CarrierProfile
  alias FermixCore.PhoneCalls.Config
  alias FermixCore.PhoneCalls.Grok
  alias FermixCore.PhoneCalls.Readiness

  # Invented values, in the 555-01XX range NANPA reserves for fiction.
  @caller "+14155550142"
  @gpt_live CarrierProfile.fetch!("telnyx_credential_v1")
  @grok CarrierProfile.fetch!("telnyx_credential_grok_v1")
  # A helper path no build carries, so the helper is missing on any host.
  @no_helper "/nonexistent/fermix-invented/fermix-sip"

  defp ready_config(overrides \\ []) do
    struct!(
      Config.normalize(
        enabled: true,
        caller_number: @caller,
        sip_username: "fermixtrunk01",
        sip_password: "invented-trunk-password"
      ),
      overrides
    )
  end

  defp grok_config(overrides \\ []),
    do: ready_config([engine: "xai_realtime", voice: "eve"] ++ overrides)

  defp inputs(overrides \\ %{}) do
    Map.merge(
      %{
        config: ready_config(),
        profile: @gpt_live,
        api_key?: true,
        api_key_unsendable?: false,
        sip_password?: true,
        primary?: true,
        durable_memory?: true,
        route?: true,
        phone_helper?: true,
        call_backend?: true
      },
      overrides
    )
  end

  defp grok_inputs(overrides \\ %{}),
    do: inputs(Map.merge(%{config: grok_config(), profile: @grok}, overrides))

  describe "decide/1" do
    test "everything in place is ready, on either profile" do
      assert Readiness.decide(inputs()) == :ready
      assert Readiness.decide(grok_inputs()) == :ready
    end

    test "a disabled section is disabled, whatever else is missing" do
      assert Readiness.decide(
               inputs(%{
                 config: ready_config(enabled: false),
                 api_key?: false,
                 primary?: false
               })
             ) == :disabled
    end

    test "each missing requirement is its own reason" do
      for {override, reason} <- [
            {%{primary?: false}, :not_primary},
            {%{durable_memory?: false}, :durable_memory_off},
            {%{api_key?: false}, :openai_api_key_missing},
            {%{config: ready_config(caller_number: nil)}, :caller_number_missing},
            {%{config: ready_config(sip_username: nil)}, :sip_username_missing},
            {%{sip_password?: false}, :sip_password_missing},
            {%{route?: false}, :egress_proxy_unsupported},
            {%{phone_helper?: false}, :phone_helper_missing},
            {%{call_backend?: false}, :call_backend_missing}
          ] do
        assert Readiness.decide(inputs(override)) == {:needs_setup, [reason]}, inspect(reason)
      end
    end

    # The key, its sendability and the proxy are the profile's own: on Grok
    # they are the SpaceXAI key and the routes the Grok transport dials.
    test "on Grok each missing requirement is its own reason, the provider's its own" do
      for {override, reason} <- [
            {%{api_key?: false}, :xai_api_key_missing},
            {%{api_key_unsendable?: true}, :xai_api_key_unsendable},
            {%{route?: false}, :xai_egress_proxy_unsupported},
            {%{phone_helper?: false}, :phone_helper_missing},
            {%{config: grok_config(caller_number: nil)}, :caller_number_missing},
            {%{sip_password?: false}, :sip_password_missing}
          ] do
        assert Readiness.decide(grok_inputs(override)) == {:needs_setup, [reason]},
               inspect(reason)
      end
    end

    # A key that is missing cannot also be one that cannot be sent, so every
    # reason but that one can be listed at once.
    test "every missing requirement is listed, in a fixed order" do
      everything_missing = %{
        api_key?: false,
        api_key_unsendable?: true,
        sip_password?: false,
        primary?: false,
        durable_memory?: false,
        route?: false,
        phone_helper?: false,
        call_backend?: false
      }

      assert Readiness.decide(
               inputs(
                 Map.put(
                   everything_missing,
                   :config,
                   ready_config(caller_number: nil, sip_username: nil)
                 )
               )
             ) ==
               {:needs_setup,
                Readiness.reasons() --
                  [
                    :openai_api_key_unsendable,
                    :xai_api_key_missing,
                    :xai_api_key_unsendable,
                    :xai_egress_proxy_unsupported
                  ]}

      assert Readiness.decide(
               grok_inputs(
                 Map.put(
                   everything_missing,
                   :config,
                   grok_config(caller_number: nil, sip_username: nil)
                 )
               )
             ) ==
               {:needs_setup,
                Readiness.reasons() --
                  [
                    :openai_api_key_missing,
                    :openai_api_key_unsendable,
                    :xai_api_key_unsendable,
                    :egress_proxy_unsupported
                  ]}
    end

    test "the reasons a release published keep their order, the new ones beside them" do
      published = [
        :not_primary,
        :durable_memory_off,
        :openai_api_key_missing,
        :openai_api_key_unsendable,
        :caller_number_missing,
        :sip_username_missing,
        :sip_password_missing,
        :egress_proxy_unsupported,
        :call_backend_missing
      ]

      assert Enum.filter(Readiness.reasons(), &(&1 in published)) == published

      assert Readiness.reasons() -- published ==
               [
                 :xai_api_key_missing,
                 :xai_api_key_unsendable,
                 :xai_egress_proxy_unsupported,
                 :phone_helper_missing
               ]
    end

    test "a stored key no request could carry is its own reason, after the key's presence" do
      assert Readiness.decide(inputs(%{api_key_unsendable?: true})) ==
               {:needs_setup, [:openai_api_key_unsendable]}

      assert Readiness.decide(inputs(%{api_key?: false, api_key_unsendable?: true})) ==
               {:needs_setup, [:openai_api_key_missing]}

      assert Readiness.decide(grok_inputs(%{api_key?: false, api_key_unsendable?: true})) ==
               {:needs_setup, [:xai_api_key_missing]}

      assert Readiness.sentence(:openai_api_key_unsendable) =~ "OpenAI API key"
      assert Readiness.sentence(:openai_api_key_unsendable) =~ "again"
      assert Readiness.sentence(:xai_api_key_unsendable) =~ "SpaceXAI API key"
    end

    # The decision is the profile's it is handed, not the section's: a call's
    # worker hands its row's, so a section moved to Grok since never judges a
    # GPT-Live call by the SpaceXAI key.
    test "the profile handed in decides, whatever engine the section now names" do
      assert Readiness.decide(inputs(%{config: grok_config(), api_key?: false})) ==
               {:needs_setup, [:openai_api_key_missing]}

      assert Readiness.decide(grok_inputs(%{config: ready_config(), api_key?: false})) ==
               {:needs_setup, [:xai_api_key_missing]}
    end

    test "each reason has one owner-readable sentence of its own" do
      sentences = Enum.map(Readiness.reasons(), &Readiness.sentence/1)

      assert Enum.all?(sentences, &(is_binary(&1) and String.ends_with?(&1, ".")))
      assert sentences == Enum.uniq(sentences)
      assert Readiness.sentence(:openai_api_key_missing) =~ "OpenAI"
      assert Readiness.sentence(:xai_api_key_missing) =~ "SpaceXAI API key"
      assert Readiness.sentence(:xai_egress_proxy_unsupported) =~ "Telnyx"
      assert Readiness.sentence(:phone_helper_missing) =~ "phone helper"
      refute Enum.any?(sentences, &(&1 =~ ~r/\bxai\b/))
    end

    # The words a release published (`priv/management`'s goldens carry them).
    test "the sentences a release published are unchanged" do
      assert Readiness.sentence(:openai_api_key_missing) ==
               "Phone calls need an OpenAI API key; a SpaceXAI key or a ChatGPT sign-in does " <>
                 "not place a GPT-Live call."

      assert Readiness.sentence(:egress_proxy_unsupported) ==
               "Phone calls keep a live connection to OpenAI that the network proxy cannot " <>
                 "carry; let OpenAI's API bypass the proxy to place calls."
    end
  end

  describe "current/1" do
    # The backend a call's turns run on is the one the composition root wires
    # (`Delegate.configured/0`): none configured, as in this test build, is
    # its own reason; a module that implements the behaviour is ready.
    test "takes the call backend from the configured delegate" do
      opts = inputs() |> Map.delete(:call_backend?) |> Map.to_list()
      saved = Application.fetch_env(:fermix_core, :phone_calls_delegate)

      on_exit(fn ->
        case saved do
          {:ok, value} -> Application.put_env(:fermix_core, :phone_calls_delegate, value)
          :error -> Application.delete_env(:fermix_core, :phone_calls_delegate)
        end
      end)

      Application.put_env(:fermix_core, :phone_calls_delegate, nil)
      assert Readiness.current(opts) == {:needs_setup, [:call_backend_missing]}

      Application.put_env(:fermix_core, :phone_calls_delegate, String)
      assert Readiness.current(opts) == {:needs_setup, [:call_backend_missing]}

      Application.put_env(
        :fermix_core,
        :phone_calls_delegate,
        FermixTestSupport.PhoneCallFakes.Delegate
      )

      assert Readiness.current(opts) == :ready
    end

    test "decides over the inputs it is handed" do
      assert Readiness.current(Map.to_list(inputs())) == :ready

      assert Readiness.current(Map.to_list(inputs(%{durable_memory?: false}))) ==
               {:needs_setup, [:durable_memory_off]}
    end

    test "refuses an input it does not take, so a stale one never goes unread" do
      assert_raise ArgumentError, ~r/openai_api_key\?/, fn ->
        Readiness.current(Map.to_list(inputs()) ++ [openai_api_key?: true])
      end
    end

    # Admission and the settings status hand no profile: the section's own.
    test "takes the profile from the section's engine when none is handed" do
      opts = inputs(%{config: grok_config()}) |> Map.delete(:profile)

      assert Readiness.current(Map.to_list(%{opts | api_key?: false})) ==
               {:needs_setup, [:xai_api_key_missing]}

      gpt_live = %{opts | config: ready_config(), api_key?: false}
      assert Readiness.current(Map.to_list(gpt_live)) == {:needs_setup, [:openai_api_key_missing]}
    end

    test "takes the trunk password's presence from the config it reads" do
      opts = inputs() |> Map.delete(:sip_password?) |> Map.to_list()

      assert Readiness.current(opts) == :ready

      unresolved = Keyword.put(opts, :config, ready_config(sip_password: "@keyring"))
      assert Readiness.current(unresolved) == {:needs_setup, [:sip_password_missing]}
    end

    # The create's own test (`OpenAILive.control_route/1`): the sideband is a
    # WebSocket, which the proxy cannot carry, so a proxy that would carry
    # OpenAI's origin is a reason, and one it bypasses is not.
    test "takes GPT-Live's route from the egress the call's create would use" do
      opts = inputs() |> Map.delete(:route?) |> Map.to_list()
      proxy = "http://proxy.invented.test:3128"

      assert Readiness.current([{:transport_opts, [egress: Egress.new(proxy: proxy)]} | opts]) ==
               {:needs_setup, [:egress_proxy_unsupported]}

      bypassed = Egress.new(proxy: proxy, proxy_bypass: ["api.openai.com"])
      assert Readiness.current([{:transport_opts, [egress: bypassed]} | opts]) == :ready
      assert Readiness.current([{:transport_opts, [egress: Egress.new([])]} | opts]) == :ready
    end

    # Grok's own (`Grok.Transport.route/1`): its voice socket, the carrier's
    # signalling and the STUN server all go around the proxy, so bypassing
    # OpenAI's API alone does not make a Grok call ready.
    test "takes Grok's route from every place its call dials" do
      opts = grok_inputs() |> Map.delete(:route?) |> Map.to_list()
      proxy = "http://proxy.invented.test:3128"

      assert Readiness.current([{:transport_opts, [egress: Egress.new(proxy: proxy)]} | opts]) ==
               {:needs_setup, [:xai_egress_proxy_unsupported]}

      openai_only = Egress.new(proxy: proxy, proxy_bypass: ["api.openai.com"])

      assert Readiness.current([{:transport_opts, [egress: openai_only]} | opts]) ==
               {:needs_setup, [:xai_egress_proxy_unsupported]}

      every_place = Egress.new(proxy: proxy, proxy_bypass: ["api.x.ai", ".telnyx.com"])
      assert Readiness.current([{:transport_opts, [egress: every_place]} | opts]) == :ready
      assert Readiness.current([{:transport_opts, [egress: Egress.new([])]} | opts]) == :ready
    end

    # The world the call runs in is its wiring's (`Manager.transport_opts/1`,
    # the composition root's): a wiring whose helper exists reads ready, one
    # that names a missing helper does not, whatever the release's default
    # path holds.
    @tag :tmp_dir
    test "judges the helper by the wiring it is handed, never a default of its own", ctx do
      helper = Path.join(ctx.tmp_dir, "fermix-sip")
      File.write!(helper, "#!/bin/sh\n")
      wiring = [sip_helper_path: helper]
      # The plan the helper's own start makes, over the same wiring.
      assert Grok.Transport.phone_helper?(wiring)

      opts = grok_inputs() |> Map.delete(:phone_helper?) |> Map.to_list()
      assert Readiness.current([{:transport_opts, wiring} | opts]) == :ready

      assert Readiness.current([{:transport_opts, [sip_helper_path: @no_helper]} | opts]) ==
               {:needs_setup, [:phone_helper_missing]}
    end

    test "with no wiring, a transport's answer is never guessed", _ctx do
      opts = grok_inputs() |> Map.delete(:phone_helper?) |> Map.to_list()

      assert_raise ArgumentError, ~r/transport_opts/, fn -> Readiness.current(opts) end
    end

    # A process that runs no phone-call subtree (a computer that only
    # connects to the home, a tree-less CLI) places no call: no transport of
    # its own is judged, and the role says why it cannot call.
    test "where no phone-call subtree runs, no transport is judged", _ctx do
      opts =
        grok_inputs(%{primary?: false})
        |> Map.drop([:phone_helper?, :route?])
        |> Map.to_list()

      assert Readiness.current([{:transport_opts, :none} | opts]) ==
               {:needs_setup, [:not_primary]}
    end

    # In a build that carries no helper, a Grok section says so before any
    # call is asked for; GPT-Live's calls run on none.
    test "takes the phone helper from the install, for Grok alone" do
      grok = grok_inputs() |> Map.delete(:phone_helper?) |> Map.to_list()
      gpt_live = inputs() |> Map.delete(:phone_helper?) |> Map.to_list()

      assert Readiness.current([{:transport_opts, [sip_helper_path: @no_helper]} | grok]) ==
               {:needs_setup, [:phone_helper_missing]}

      assert Readiness.current([{:transport_opts, [sip_helper_path: @no_helper]} | gpt_live]) ==
               :ready
    end

    test "a Grok section missing its key and the helper names both, in order" do
      providers = Application.fetch_env(:fermix_core, :providers)
      on_exit(fn -> restore(:providers, providers) end)
      Application.put_env(:fermix_core, :providers, openai: [api_key: "sk-invented"])

      opts =
        grok_inputs()
        |> Map.drop([:profile, :api_key?, :api_key_unsendable?, :phone_helper?])
        |> Map.to_list()

      assert Readiness.current([{:transport_opts, [sip_helper_path: @no_helper]} | opts]) ==
               {:needs_setup, [:xai_api_key_missing, :phone_helper_missing]}
    end

    test "a SpaceXAI key never satisfies GPT-Live, and an OpenAI key never satisfies Grok" do
      providers = Application.fetch_env(:fermix_core, :providers)
      on_exit(fn -> restore(:providers, providers) end)
      gpt_live = inputs() |> Map.drop([:api_key?, :api_key_unsendable?]) |> Map.to_list()
      grok = grok_inputs() |> Map.drop([:api_key?, :api_key_unsendable?]) |> Map.to_list()

      Application.put_env(:fermix_core, :providers, xai: [api_key: "xai-invented"])
      assert Readiness.current(gpt_live) == {:needs_setup, [:openai_api_key_missing]}
      assert Readiness.current(grok) == :ready

      Application.put_env(:fermix_core, :providers, openai: [api_key: "sk-invented"])
      assert Readiness.current(gpt_live) == :ready
      assert Readiness.current(grok) == {:needs_setup, [:xai_api_key_missing]}

      Application.put_env(:fermix_core, :providers,
        openai: [api_key: "sk-invented"],
        xai: [api_key: "xai-invented"]
      )

      assert Readiness.current(gpt_live) == :ready
      assert Readiness.current(grok) == :ready
    end

    # The transports' own rule (`CallTransport.sendable_api_key?/1`): a bearer
    # token is printable ASCII with no space, so a key saved with a trailing
    # line break is found here, not when a call ends `create_not_sent`.
    test "a stored key the transport would refuse is found before any call, on each profile" do
      providers = Application.fetch_env(:fermix_core, :providers)
      on_exit(fn -> restore(:providers, providers) end)

      for {provider, opts, reason, missing} <- [
            {:openai, inputs(), :openai_api_key_unsendable, :openai_api_key_missing},
            {:xai, grok_inputs(), :xai_api_key_unsendable, :xai_api_key_missing}
          ] do
        opts = opts |> Map.drop([:api_key?, :api_key_unsendable?]) |> Map.to_list()

        for key <- [
              "sk-invented\n",
              "sk-invented ",
              "sk invented",
              "sk-\tinvented",
              "sk-invénted"
            ] do
          Application.put_env(:fermix_core, :providers, [{provider, [api_key: key]}])
          assert Readiness.current(opts) == {:needs_setup, [reason]}, inspect(key)
        end

        Application.put_env(:fermix_core, :providers, [
          {provider, [api_key: "sk-proj-Invented_0123-xyz"]}
        ])

        assert Readiness.current(opts) == :ready

        Application.put_env(:fermix_core, :providers, [{provider, [api_key: "@keyring"]}])
        assert Readiness.current(opts) == {:needs_setup, [missing]}
      end
    end
  end

  defp restore(key, {:ok, value}), do: Application.put_env(:fermix_core, key, value)
  defp restore(key, :error), do: Application.delete_env(:fermix_core, key)
end
