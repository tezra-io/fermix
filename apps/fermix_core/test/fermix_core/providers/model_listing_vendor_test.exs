defmodule FermixCore.Providers.ModelListingVendorTest do
  # Not async: the key and the auth mode come from the provider configuration,
  # which is global. Every request goes to a Req.Test stub; no key is real.
  use ExUnit.Case, async: false

  alias FermixCore.Providers.Descriptor
  alias FermixCore.Providers.ModelListing
  alias FermixCore.Setup.SecretWriter
  alias FermixTestSupport.TelemetryCapture

  @fixtures Path.expand("../../fixtures/providers", __DIR__)

  setup_all do
    read = fn name -> @fixtures |> Path.join(name) |> File.read!() |> Jason.decode!() end

    %{
      bodies: %{
        openai: read.("openai_models.json"),
        anthropic: read.("anthropic_models.json"),
        xai: read.("xai_language_models.json")
      }
    }
  end

  # The configuration is established here, not assumed: config/runtime.exs
  # reads each vendor's key from the shell, so a shell that exports one has it.
  setup do
    previous = Application.get_env(:fermix_core, :providers, [])
    on_exit(fn -> Application.put_env(:fermix_core, :providers, previous) end)

    configure = fn blocks ->
      kept = Keyword.drop(previous, [:openai, :anthropic, :xai])
      Application.put_env(:fermix_core, :providers, blocks ++ kept)
    end

    configure.([])
    %{configure: configure}
  end

  describe "vendor_listed?/1" do
    test "OpenAI, Anthropic and SpaceXAI, and no provider with a live listing" do
      assert Enum.filter(Descriptor.ids(), &ModelListing.vendor_listed?/1) ==
               [:openai, :anthropic, :xai]

      for provider <- [:openai, :anthropic, :xai], do: refute(ModelListing.live?(provider))
    end
  end

  describe "vendor_models/2" do
    test "OpenAI is read from /models with the configured key as a bearer", ctx do
      ctx.configure.(openai: [api_key: "sk-configured"])

      Req.Test.stub(__MODULE__, fn conn ->
        assert conn.request_path == "/v1/models"
        assert conn.query_string == ""
        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer sk-configured"]
        Req.Test.json(conn, ctx.bodies.openai)
      end)

      assert {:ok, ["gpt-6.2-sol", "gpt-6.2-astra" | _rest]} =
               ModelListing.vendor_models(:openai, stub())
    end

    test "Anthropic is read with the adapter's own headers and one page of a thousand", ctx do
      ctx.configure.(anthropic: [api_key: "sk-ant-configured"])

      Req.Test.stub(__MODULE__, fn conn ->
        assert conn.request_path == "/v1/models"
        assert conn.query_string == "limit=1000"
        assert Plug.Conn.get_req_header(conn, "x-api-key") == ["sk-ant-configured"]
        assert Plug.Conn.get_req_header(conn, "anthropic-version") == ["2023-06-01"]
        assert Plug.Conn.get_req_header(conn, "authorization") == []
        Req.Test.json(conn, ctx.bodies.anthropic)
      end)

      assert {:ok, ["claude-fable-5-2" | _rest]} = ModelListing.vendor_models(:anthropic, stub())
    end

    test "SpaceXAI is read from /language-models with its key as a bearer", ctx do
      ctx.configure.(xai: [api_key: "xai-configured"])

      Req.Test.stub(__MODULE__, fn conn ->
        assert conn.request_path == "/v1/language-models"
        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer xai-configured"]
        Req.Test.json(conn, ctx.bodies.xai)
      end)

      assert {:ok, ["grok-4.7" | _rest]} = ModelListing.vendor_models(:xai, stub())
    end

    test "a key passed in is the one used", ctx do
      ctx.configure.(openai: [api_key: "sk-configured"])

      Req.Test.stub(__MODULE__, fn conn ->
        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer sk-typed"]
        Req.Test.json(conn, ctx.bodies.openai)
      end)

      assert {:ok, [_first | _rest]} =
               ModelListing.vendor_models(:openai, [api_key: "sk-typed"] ++ stub())
    end

    # Not asked is not a failed read: no request was made, by design.
    test "with no key, or one that never loaded, nothing is asked", ctx do
      stub_refusing_requests()

      assert {:not_asked, sentence} = ModelListing.vendor_models(:xai, stub())
      assert sentence =~ "SpaceXAI has no API key"

      ctx.configure.(openai: [api_key: SecretWriter.sentinel_for(:keyring)])
      assert {:not_asked, sentence} = ModelListing.vendor_models(:openai, stub())
      assert sentence =~ "OpenAI has no API key"

      refute_received :requested
    end

    # The stored key must never ride an OAuth route (`RouteResolver`): a
    # provider signed in with a subscription bills that sign-in.
    test "a provider on a sign-in is not read with any key", ctx do
      stub_refusing_requests()

      for mode <- [:oauth, "oauth"] do
        ctx.configure.(anthropic: [auth_mode: mode, api_key: "sk-ant-configured"])

        assert {:not_asked, sentence} =
                 ModelListing.vendor_models(:anthropic, [api_key: "sk-ant-typed"] ++ stub())

        assert sentence =~ "Anthropic runs on a sign-in"
      end

      refute_received :requested
    end

    test "a refused key is that error", ctx do
      ctx.configure.(openai: [api_key: "sk-revoked"])
      Req.Test.stub(__MODULE__, &Plug.Conn.send_resp(&1, 401, "{}"))

      assert {:error, reason} = ModelListing.vendor_models(:openai, stub())
      assert reason =~ "HTTP 401"
    end

    # A read with the person's own key is a call on that credential, so it
    # rides the provider-call stream as the ChatGPT and Vercel listings do.
    test "a read with a key is a provider call, ok or not, and no key makes none", ctx do
      TelemetryCapture.attach([[:fermix, :provider, :call]], :emitter)
      ctx.configure.(xai: [api_key: "xai-configured"])
      Req.Test.stub(__MODULE__, &Req.Test.json(&1, ctx.bodies.xai))

      assert {:ok, ids} = ModelListing.vendor_models(:xai, stub())
      count = length(ids)

      assert_receive {:telemetry, [:fermix, :provider, :call], _measurements,
                      %{
                        provider: :xai,
                        adapter: :model_listing,
                        status: :ok,
                        models_count: ^count
                      }}

      Req.Test.stub(__MODULE__, &Plug.Conn.send_resp(&1, 503, "{}"))
      assert {:error, reason} = ModelListing.vendor_models(:xai, stub())

      assert_receive {:telemetry, [:fermix, :provider, :call], _measurements,
                      %{provider: :xai, status: :error, error: ^reason}}

      ctx.configure.([])
      assert {:not_asked, _sentence} = ModelListing.vendor_models(:xai, stub())
      refute_received {:telemetry, [:fermix, :provider, :call], _measurements, _metadata}
    end

    test "a provider that keeps its shipped list has no vendor read" do
      for provider <- [:mistral, :openrouter, :openai_codex] do
        assert_raise FunctionClauseError, fn ->
          apply(ModelListing, :vendor_models, [provider, []])
        end
      end
    end
  end

  defp stub, do: [req_options: [plug: {Req.Test, __MODULE__}]]

  defp stub_refusing_requests do
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(test, :requested)
      Plug.Conn.send_resp(conn, 500, "{}")
    end)
  end
end
