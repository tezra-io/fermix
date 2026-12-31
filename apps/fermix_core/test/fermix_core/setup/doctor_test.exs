defmodule FermixCore.Setup.DoctorTest do
  use ExUnit.Case, async: false

  alias FermixCore.Auth.ChatGPT
  alias FermixCore.Auth.Store
  alias FermixCore.Computers.Switches
  alias FermixCore.Realtime.Config, as: RealtimeConfig
  alias FermixCore.Setup.Doctor
  alias FermixCore.Transcription.Local.Packs
  alias FermixCore.Transcription.Local.SidecarInstaller, as: SttInstaller

  defmodule HealthyChannel do
    def health_check(opts) do
      send(Keyword.fetch!(opts, :test_pid), {:channel_health_checked, :healthy})
      {:ok, %{detail: "healthy channel ok", latency_ms: 3}}
    end
  end

  defmodule DisabledChannel do
    def health_check(opts) do
      send(Keyword.fetch!(opts, :test_pid), {:channel_health_checked, :disabled})
      {:ok, %{detail: "disabled channel ok", latency_ms: 3}}
    end
  end

  setup do
    original_providers = Application.get_env(:fermix_core, :providers, [])
    original_agent = Application.get_env(:fermix_core, :agent, [])
    original_compaction = Application.get_env(:fermix_core, :compaction, [])
    original_tools = Application.get_env(:fermix_core, :tools, [])
    original_registry = Application.get_env(:fermix_channels, :channel_registry)

    original_channels =
      for channel <- [:telegram, :whatsapp, :discord, :slack, :signal, :imessage, :acp, :mobile],
          into: %{} do
        {channel, Application.get_env(:fermix_channels, channel, [])}
      end

    on_exit(fn ->
      Application.put_env(:fermix_core, :providers, original_providers)
      Application.put_env(:fermix_core, :agent, original_agent)
      Application.put_env(:fermix_core, :compaction, original_compaction)
      Application.put_env(:fermix_core, :tools, original_tools)
      restore_env(:fermix_channels, :channel_registry, original_registry)
      Application.delete_env(:fermix_channels, :healthy_channel)
      Application.delete_env(:fermix_channels, :disabled_channel)

      Enum.each(original_channels, fn {channel, config} ->
        Application.put_env(:fermix_channels, channel, config)
      end)
    end)

    :ok
  end

  defp put_provider(provider, config) do
    Application.put_env(
      :fermix_core,
      :providers,
      [{provider, config}] ++ Application.get_env(:fermix_core, :providers, [])
    )
  end

  defp set_active(provider) do
    Application.put_env(:fermix_core, :agent, name: "fermix", provider: provider)
  end

  defp tmp_dir do
    Path.join(System.tmp_dir!(), "fermix_doctor_#{System.unique_integer([:positive])}")
  end

  describe "computer_use_permissions/0" do
    setup do
      original = Application.get_env(:fermix_core, :computer_use, [])
      on_exit(fn -> Application.put_env(:fermix_core, :computer_use, original) end)
      :ok
    end

    test "reports :disabled without spawning the sidecar when the feature is off" do
      # Establish the precondition rather than trusting global env (hermetic rule):
      # disabled short-circuits before installed?/probe, so this is deterministic.
      Application.put_env(:fermix_core, :computer_use, enabled: false)
      assert {:ok, %{state: :disabled}} = Doctor.computer_use_permissions()
    end

    # The helper's two rights read right on a computer whose server uses its
    # screen, where nothing but that switch says computer use is on.
    test "a linked computer's rights are read once its server may use the screen" do
      original = Application.get_env(:fermix_core, :computer, [])
      on_exit(fn -> Application.put_env(:fermix_core, :computer, original) end)
      Application.put_env(:fermix_core, :computer_use, enabled: false)
      opts = [role: :device, installed?: fn -> false end]

      Application.put_env(:fermix_core, :computer, Switches.only([:browser]))
      assert {:ok, %{state: :disabled}} = Doctor.computer_use_permissions(opts)

      Application.put_env(:fermix_core, :computer, Switches.only([:computer_use]))
      assert {:ok, %{state: :not_installed}} = Doctor.computer_use_permissions(opts)
    end
  end

  describe "active_provider/0" do
    test "defaults to :openai when agent.provider is unset" do
      Application.delete_env(:fermix_core, :agent)
      assert Doctor.active_provider() == :openai
    end

    test "returns the configured provider" do
      set_active(:openai_codex)
      assert Doctor.active_provider() == :openai_codex
    end

    test "raises ArgumentError on garbage atom (e.g. user typo)" do
      Application.put_env(:fermix_core, :agent, name: "fermix", provider: :openia)

      assert_raise ArgumentError, ~r/unknown provider :openia/, fn ->
        Doctor.active_provider()
      end
    end
  end

  describe "probe_provider/2 — unknown provider" do
    test "raises ArgumentError" do
      assert_raise ArgumentError, ~r/unknown provider :gemini/, fn ->
        Doctor.probe_provider(:gemini)
      end
    end
  end

  describe "probe_provider/2 — :openai" do
    test "returns ok with model and latency on 200" do
      put_provider(:openai, api_key: "sk-test", default_model: "gpt-5.5")

      plug = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert body =~ "gpt-5.5"
        assert ["Bearer sk-test"] = Plug.Conn.get_req_header(conn, "authorization")

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, ~s({"ok": true}))
      end

      assert {:ok, %{provider: :openai, model: "gpt-5.5", latency_ms: ms}} =
               Doctor.probe_provider(:openai, req_options: [plug: plug])

      assert is_integer(ms) and ms >= 0
    end

    # `fermix setup --openai-base-url` writes a root, as the adapter reads it.
    test "probes a configured root base_url at the /responses endpoint (matches the adapter)" do
      put_provider(:openai, api_key: "sk-test", base_url: "http://127.0.0.1:18081/v1")
      test_pid = self()

      plug = fn conn ->
        send(test_pid, {:probed, conn.host, conn.port, conn.request_path})
        Plug.Conn.send_resp(conn, 200, ~s({"ok": true}))
      end

      assert {:ok, %{provider: :openai}} =
               Doctor.probe_provider(:openai, req_options: [plug: plug])

      assert_received {:probed, "127.0.0.1", 18_081, "/v1/responses"}
    end

    test "returns auth_scope_mismatch on 401" do
      put_provider(:openai, api_key: "sk-bad")

      plug = fn conn ->
        Plug.Conn.send_resp(conn, 401, ~s({"error":{"message":"unauthorized"}}))
      end

      assert {:error, {:auth_scope_mismatch, surface, hint}} =
               Doctor.probe_provider(:openai, req_options: [plug: plug])

      assert surface =~ "api.openai.com"
      assert hint =~ "api.responses.write"
    end

    test "returns auth_scope_mismatch on 403" do
      put_provider(:openai, api_key: "sk-test")

      plug = fn conn -> Plug.Conn.send_resp(conn, 403, "{}") end

      assert {:error, {:auth_scope_mismatch, _surface, _hint}} =
               Doctor.probe_provider(:openai, req_options: [plug: plug])
    end

    test "returns server_error on 5xx" do
      put_provider(:openai, api_key: "sk-test")

      plug = fn conn -> Plug.Conn.send_resp(conn, 500, ~s({"error":"boom"})) end

      assert {:error, {:server_error, 500, _body}} =
               Doctor.probe_provider(:openai, req_options: [plug: plug])
    end

    test "returns server_error on 4xx (non-401/403)" do
      put_provider(:openai, api_key: "sk-test")

      plug = fn conn -> Plug.Conn.send_resp(conn, 429, ~s({"error":"rate limit"})) end

      assert {:error, {:server_error, 429, _body}} =
               Doctor.probe_provider(:openai, req_options: [plug: plug])
    end

    test "returns misconfigured when api_key is missing" do
      Application.put_env(:fermix_core, :providers, openai: [])

      assert {:error, {:misconfigured, message}} = Doctor.probe_provider(:openai)
      assert message =~ "openai"
      assert message =~ "api_key"
    end

    test "returns misconfigured when api_key is empty string" do
      put_provider(:openai, api_key: "")

      assert {:error, {:misconfigured, _}} = Doctor.probe_provider(:openai)
    end

    test "does not use OAuth for the regular OpenAI provider" do
      put_provider(:openai, auth_mode: :oauth, default_model: "gpt-5.5")

      assert {:error, {:misconfigured, message}} = Doctor.probe_provider(:openai)
      assert message =~ "openai"
      assert message =~ "api_key"
    end

    test "uses ModelCatalog default when default_model is unset" do
      put_provider(:openai, api_key: "sk-test")
      seen_model = :counters.new(1, [])

      plug = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        if body =~ "gpt-6-astra", do: :counters.add(seen_model, 1, 1)
        Plug.Conn.send_resp(conn, 200, "{}")
      end

      assert {:ok, %{model: "gpt-6-astra"}} =
               Doctor.probe_provider(:openai, req_options: [plug: plug])

      assert :counters.get(seen_model, 1) == 1
    end
  end

  # The voice call's key is the voice provider's own whatever the primary is, so
  # an install that chats through Codex or a SpaceXAI sign-in has a key no
  # provider probe reaches. The probe asks the vendor the engine dials.
  describe "probe_voice_key/2" do
    test "reads the model list with the key and sends no prompt" do
      put_provider(:openai, api_key: "sk-test")

      plug = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert conn.method == "GET"
        assert conn.host == "api.openai.com"
        assert conn.request_path == "/v1/models"
        assert body == ""
        assert ["Bearer sk-test"] = Plug.Conn.get_req_header(conn, "authorization")
        Plug.Conn.send_resp(conn, 200, ~s({"object":"list","data":[]}))
      end

      assert {:ok, %{latency_ms: ms}} =
               Doctor.probe_voice_key(openai_voice(), req_options: [plug: plug])

      assert is_integer(ms) and ms >= 0
    end

    # OpenAI's message for a refused key quotes the key's tail, so the result
    # carries the status and the code and nothing else from the body.
    test "a refused key answers its status and code, never OpenAI's message" do
      put_provider(:openai, api_key: "sk-bad-abcd")

      error = %{
        "message" => "Incorrect API key provided: sk-bad-abcd",
        "type" => "invalid_request_error",
        "code" => "invalid_api_key"
      }

      plug = fn conn -> json(conn, 401, Jason.encode!(%{"error" => error})) end

      result = Doctor.probe_voice_key(openai_voice(), req_options: [plug: plug])

      assert result == {:error, {:refused, 401, "invalid_api_key"}}
      refute inspect(result) =~ "abcd"
    end

    test "a refusal without a code answers its status alone" do
      put_provider(:openai, api_key: "sk-restricted")

      plug = fn conn ->
        json(
          conn,
          403,
          ~s({"error":{"message":"You have insufficient permissions","code":null}})
        )
      end

      assert {:error, {:refused, 403, nil}} =
               Doctor.probe_voice_key(openai_voice(), req_options: [plug: plug])
    end

    test "a code that is not an identifier is dropped" do
      put_provider(:openai, api_key: "sk-test")

      plug = fn conn ->
        json(conn, 401, ~s({"error":{"code":"key sk-test is wrong"}}))
      end

      assert {:error, {:refused, 401, nil}} =
               Doctor.probe_voice_key(openai_voice(), req_options: [plug: plug])
    end

    test "a body that is not an OpenAI error is a refusal without a code" do
      put_provider(:openai, api_key: "sk-test")

      plug = fn conn -> Plug.Conn.send_resp(conn, 401, "Unauthorized") end

      assert {:error, {:refused, 401, nil}} =
               Doctor.probe_voice_key(openai_voice(), req_options: [plug: plug])
    end

    test "any other status is a server error carrying no body" do
      put_provider(:openai, api_key: "sk-test")

      plug = fn conn -> Plug.Conn.send_resp(conn, 503, ~s({"error":"busy"})) end

      assert {:error, {:server_error, 503}} =
               Doctor.probe_voice_key(openai_voice(), req_options: [plug: plug])
    end

    test "a transport failure is a network error" do
      put_provider(:openai, api_key: "sk-test")
      adapter = fn req -> {req, %Req.TransportError{reason: :econnrefused}} end

      assert {:error, {:network, %Req.TransportError{reason: :econnrefused}}} =
               Doctor.probe_voice_key(openai_voice(), req_options: [adapter: adapter])
    end

    test "no saved key makes no request" do
      Application.put_env(:fermix_core, :providers, openai: [])
      adapter = fn _req -> flunk("a probe with no key reached the network") end

      assert {:error, :no_key} =
               Doctor.probe_voice_key(openai_voice(), req_options: [adapter: adapter])
    end

    test "an unresolved secret reference makes no request" do
      put_provider(:openai, api_key: "@keyring")
      adapter = fn _req -> flunk("an unresolved reference reached the network") end

      assert {:error, :no_key} =
               Doctor.probe_voice_key(openai_voice(), req_options: [adapter: adapter])
    end

    test "Grok reads the SpaceXAI model list with the SpaceXAI key, never OpenAI's" do
      put_provider(:openai, api_key: "sk-other")
      put_provider(:xai, api_key: "xai-test")

      plug = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert conn.method == "GET"
        assert conn.host == "api.x.ai"
        assert conn.request_path == "/v1/models"
        assert body == ""
        assert ["Bearer xai-test"] = Plug.Conn.get_req_header(conn, "authorization")
        json(conn, 200, ~s({"object":"list","data":[]}))
      end

      assert {:ok, %{latency_ms: ms}} =
               Doctor.probe_voice_key(grok_voice(), req_options: [plug: plug])

      assert is_integer(ms) and ms >= 0
    end

    # SpaceXAI answers a key it does not accept with 400 and a message that
    # quotes the key, so only the status crosses.
    test "a refused SpaceXAI key answers its status, never SpaceXAI's message" do
      put_provider(:xai, api_key: "xai-bad-wxyz")

      body =
        Jason.encode!(%{
          "code" => "Client specified an invalid argument",
          "error" => "Incorrect API key provided: xa***yz."
        })

      for status <- [400, 401, 403] do
        plug = fn conn -> json(conn, status, body) end
        result = Doctor.probe_voice_key(grok_voice(), req_options: [plug: plug])

        assert result == {:error, {:refused, status, nil}}
        refute inspect(result) =~ "Incorrect"
      end
    end

    test "a SpaceXAI refusal keeps a code that is an identifier" do
      put_provider(:xai, api_key: "xai-test")

      plug = fn conn -> json(conn, 403, ~s({"code":"permission_denied","error":"no"})) end

      assert {:error, {:refused, 403, "permission_denied"}} =
               Doctor.probe_voice_key(grok_voice(), req_options: [plug: plug])
    end

    test "any other SpaceXAI status is a server error carrying no body" do
      put_provider(:xai, api_key: "xai-test")

      plug = fn conn -> Plug.Conn.send_resp(conn, 503, ~s({"error":"busy"})) end

      assert {:error, {:server_error, 503}} =
               Doctor.probe_voice_key(grok_voice(), req_options: [plug: plug])
    end

    test "a SpaceXAI sign-in with no API key makes no request" do
      Application.put_env(:fermix_core, :providers, xai: [auth_mode: :oauth])
      adapter = fn _req -> flunk("a sign-in reached the voice key probe") end

      assert {:error, :no_key} =
               Doctor.probe_voice_key(grok_voice(), req_options: [adapter: adapter])
    end

    defp openai_voice, do: RealtimeConfig.normalize(enabled: true)
    defp grok_voice, do: RealtimeConfig.normalize(enabled: true, engine: "xai_realtime")

    # OpenAI answers errors as JSON, which is what lets Req decode the code.
    defp json(conn, status, body) do
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, body)
    end
  end

  describe "probe_provider/2 — :anthropic" do
    test "sends x-api-key header and anthropic-version" do
      put_provider(:anthropic, api_key: "sk-ant-test", default_model: "claude-sonnet-4-6")

      plug = fn conn ->
        assert ["sk-ant-test"] = Plug.Conn.get_req_header(conn, "x-api-key")
        assert ["2023-06-01"] = Plug.Conn.get_req_header(conn, "anthropic-version")
        Plug.Conn.send_resp(conn, 200, ~s({"id":"x"}))
      end

      assert {:ok, %{provider: :anthropic, model: "claude-sonnet-4-6"}} =
               Doctor.probe_provider(:anthropic, req_options: [plug: plug])
    end

    # `fermix setup --anthropic-base-url` writes a root, as the adapter reads it.
    test "probes a configured root base_url at the /messages endpoint (matches the adapter)" do
      put_provider(:anthropic, api_key: "sk-ant-test", base_url: "http://127.0.0.1:18080/v1")
      test_pid = self()

      plug = fn conn ->
        send(test_pid, {:probed, conn.host, conn.port, conn.request_path})
        Plug.Conn.send_resp(conn, 200, ~s({"id":"x"}))
      end

      assert {:ok, %{provider: :anthropic}} =
               Doctor.probe_provider(:anthropic, req_options: [plug: plug])

      assert_received {:probed, "127.0.0.1", 18_080, "/v1/messages"}
    end

    test "returns auth_scope_mismatch on 401 with anthropic-specific hint" do
      put_provider(:anthropic, api_key: "sk-ant-bad")

      plug = fn conn -> Plug.Conn.send_resp(conn, 401, "{}") end

      assert {:error, {:auth_scope_mismatch, surface, hint}} =
               Doctor.probe_provider(:anthropic, req_options: [plug: plug])

      assert surface =~ "anthropic"
      assert hint =~ "Anthropic"
    end

    test "returns misconfigured when api_key missing" do
      Application.put_env(:fermix_core, :providers, anthropic: [])

      assert {:error, {:misconfigured, message}} = Doctor.probe_provider(:anthropic)
      assert message =~ "anthropic"
    end

    test "oauth mode probes with bearer auth and Claude Code identity headers" do
      put_provider(:anthropic, auth_mode: "oauth", default_model: "claude-sonnet-4-6")

      plug = fn conn ->
        assert ["Bearer sub-tok"] = Plug.Conn.get_req_header(conn, "authorization")
        assert [] = Plug.Conn.get_req_header(conn, "x-api-key")
        assert [beta] = Plug.Conn.get_req_header(conn, "anthropic-beta")
        assert beta =~ "oauth-2025-04-20"
        Plug.Conn.send_resp(conn, 200, ~s({"id":"x"}))
      end

      assert {:ok, %{provider: :anthropic, model: "claude-sonnet-4-6"}} =
               Doctor.probe_provider(:anthropic,
                 access_token: "sub-tok",
                 req_options: [plug: plug]
               )
    end

    test "oauth mode reads the bearer from the auth store when no token is supplied" do
      dir = tmp_dir()
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(dir) end)
      auth_path = Path.join(dir, "auth.json")

      :ok =
        Store.write(
          "anthropic_oauth",
          %{
            auth_mode: "setup_token",
            provider: "anthropic",
            tokens: %{access_token: "stored-sub-tok", refresh_token: nil},
            expires_at: nil,
            last_refresh: nil
          },
          auth_path
        )

      put_provider(:anthropic, auth_mode: "oauth")

      plug = fn conn ->
        assert ["Bearer stored-sub-tok"] = Plug.Conn.get_req_header(conn, "authorization")
        Plug.Conn.send_resp(conn, 200, ~s({"id":"x"}))
      end

      assert {:ok, %{provider: :anthropic}} =
               Doctor.probe_provider(:anthropic,
                 fermix_auth_path: auth_path,
                 req_options: [plug: plug]
               )
    end

    test "oauth mode without stored credentials is misconfigured" do
      dir = tmp_dir()
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(dir) end)
      put_provider(:anthropic, auth_mode: "oauth")

      assert {:error, {:misconfigured, message}} =
               Doctor.probe_provider(:anthropic,
                 fermix_auth_path: Path.join(dir, "missing.json")
               )

      assert message =~ "anthropic"
    end
  end

  describe "probe_provider/2 — :xai" do
    test "sends bearer auth to the responses endpoint" do
      put_provider(:xai, api_key: "xai-key", default_model: "grok-4.3")

      plug = fn conn ->
        assert ["Bearer xai-key"] = Plug.Conn.get_req_header(conn, "authorization")
        Plug.Conn.send_resp(conn, 200, ~s({"id":"x"}))
      end

      assert {:ok, %{provider: :xai, model: "grok-4.3"}} =
               Doctor.probe_provider(:xai, req_options: [plug: plug])
    end

    test "probes a configured root base_url at the /responses endpoint (matches the adapter)" do
      put_provider(:xai, api_key: "xai-key", base_url: "https://xai-proxy.example/v1")

      plug = fn conn ->
        # The runtime adapter treats base_url as a root and appends
        # /responses; the probe must hit the same URL, not the root.
        assert conn.host == "xai-proxy.example"
        assert conn.request_path == "/v1/responses"
        Plug.Conn.send_resp(conn, 200, ~s({"id":"x"}))
      end

      assert {:ok, %{provider: :xai}} =
               Doctor.probe_provider(:xai, req_options: [plug: plug])
    end

    test "returns auth_scope_mismatch on 401 with an xai-specific hint" do
      put_provider(:xai, api_key: "xai-bad")

      plug = fn conn -> Plug.Conn.send_resp(conn, 401, "{}") end

      assert {:error, {:auth_scope_mismatch, surface, hint}} =
               Doctor.probe_provider(:xai, req_options: [plug: plug])

      assert surface =~ "api.x.ai"
      assert hint =~ "SpaceXAI"
    end

    test "returns misconfigured when api_key missing" do
      Application.put_env(:fermix_core, :providers, xai: [])

      assert {:error, {:misconfigured, message}} = Doctor.probe_provider(:xai)
      assert message =~ "xai"
    end

    test "oauth mode probes with the stored subscription bearer" do
      put_provider(:xai, auth_mode: "oauth", default_model: "grok-4.3")

      plug = fn conn ->
        assert ["Bearer sub-tok"] = Plug.Conn.get_req_header(conn, "authorization")
        Plug.Conn.send_resp(conn, 200, ~s({"id":"x"}))
      end

      assert {:ok, %{provider: :xai, model: "grok-4.3"}} =
               Doctor.probe_provider(:xai, access_token: "sub-tok", req_options: [plug: plug])
    end

    test "oauth 401 maps to the subscription reconnect hint" do
      put_provider(:xai, auth_mode: "oauth")

      plug = fn conn -> Plug.Conn.send_resp(conn, 401, "{}") end

      assert {:error, {:auth_scope_mismatch, surface, hint}} =
               Doctor.probe_provider(:xai, access_token: "sub-tok", req_options: [plug: plug])

      assert surface =~ "Grok subscription"
      assert hint =~ "fermix auth login --provider xai"
    end

    test "oauth mode without stored credentials is misconfigured" do
      dir = tmp_dir()
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(dir) end)
      put_provider(:xai, auth_mode: "oauth")

      assert {:error, {:misconfigured, message}} =
               Doctor.probe_provider(:xai, fermix_auth_path: Path.join(dir, "missing.json"))

      assert message =~ "xai"
    end
  end

  describe "probe_provider/2 — :openrouter" do
    test "sends a 1-token chat completion with attribution headers (mirrors the adapter)" do
      put_provider(:openrouter, api_key: "sk-or-key", default_model: "z-ai/glm-5.1")

      plug = fn conn ->
        assert ["Bearer sk-or-key"] = Plug.Conn.get_req_header(conn, "authorization")
        assert ["https://fermix.sh"] = Plug.Conn.get_req_header(conn, "http-referer")
        assert ["Fermix"] = Plug.Conn.get_req_header(conn, "x-title")
        assert conn.request_path == "/api/v1/chat/completions"
        Plug.Conn.send_resp(conn, 200, ~s({"id":"or-1"}))
      end

      assert {:ok, %{provider: :openrouter, model: "z-ai/glm-5.1"}} =
               Doctor.probe_provider(:openrouter, req_options: [plug: plug])
    end

    test "classifies a 401 as auth_scope_mismatch with an OpenRouter hint" do
      put_provider(:openrouter, api_key: "sk-or-bad")

      plug = fn conn -> Plug.Conn.send_resp(conn, 401, ~s({"error":"bad key"})) end

      assert {:error, {:auth_scope_mismatch, "openrouter.ai API key", hint}} =
               Doctor.probe_provider(:openrouter, req_options: [plug: plug])

      assert hint =~ "OpenRouter API key rejected"
    end

    test "reports missing api_key as misconfigured" do
      put_provider(:openrouter, [])

      assert {:error, {:misconfigured, message}} = Doctor.probe_provider(:openrouter)
      assert message =~ "openrouter provider has no api_key"
    end
  end

  # M49 §2: Venice's /models answers 200 with no key at all, so only an
  # authenticated endpoint proves the credential. /api_keys/rate_limits is the
  # cheapest one and costs nothing.
  describe "probe_provider/2 — :venice" do
    test "reads the key-scoped rate limits rather than the public model list" do
      put_provider(:venice, api_key: "vk-key", default_model: "grok-4-6")

      plug = fn conn ->
        assert conn.method == "GET"
        assert conn.request_path == "/api/v1/api_keys/rate_limits"
        assert ["Bearer vk-key"] = Plug.Conn.get_req_header(conn, "authorization")
        Plug.Conn.send_resp(conn, 200, ~s({"data":{"accessPermitted":true}}))
      end

      assert {:ok, %{provider: :venice, model: "grok-4-6"}} =
               Doctor.probe_provider(:venice, req_options: [plug: plug])
    end

    test "classifies a 401 as auth_scope_mismatch with a Venice hint" do
      put_provider(:venice, api_key: "vk-bad")

      plug = fn conn -> Plug.Conn.send_resp(conn, 401, ~s({"error":"Authentication failed"})) end

      assert {:error, {:auth_scope_mismatch, "venice.ai API key", hint}} =
               Doctor.probe_provider(:venice, req_options: [plug: plug])

      assert hint =~ "Venice API key rejected"
    end

    # An account with no credit left answers 402. It keeps the generic
    # server_error kind every provider's non-auth status takes: the probe_error
    # vocabulary is the management wire, and one provider's status code does not
    # earn a kind of its own.
    test "reports a 402 out-of-credit account as a server error carrying the status" do
      put_provider(:venice, api_key: "vk-broke")

      plug = fn conn -> Plug.Conn.send_resp(conn, 402, ~s({"error":"INSUFFICIENT_BALANCE"})) end

      assert {:error, {:server_error, 402, _body}} =
               Doctor.probe_provider(:venice, req_options: [plug: plug])
    end

    test "reports missing api_key as misconfigured" do
      put_provider(:venice, [])

      assert {:error, {:misconfigured, message}} = Doctor.probe_provider(:venice)
      assert message =~ "venice provider has no api_key"
    end
  end

  # M105 §3.4: the gateway's /models is public, so the probe is a one-token
  # chat completion on the endpoint a turn calls, with the attribution headers
  # the adapter sends: 200 proves the key and the model id and that the account
  # may spend, 401 rejects the key, and 402 means no credit is left or a budget
  # set on the key is spent.
  describe "probe_provider/2 — :vercel" do
    test "sends a 1-token chat completion with attribution headers (mirrors the adapter)" do
      put_provider(:vercel, api_key: "vck-key", default_model: "spacexai/grok-4.7")

      plug = fn conn ->
        assert conn.method == "POST"
        assert conn.request_path == "/v1/chat/completions"
        assert ["Bearer vck-key"] = Plug.Conn.get_req_header(conn, "authorization")
        assert ["https://fermix.sh"] = Plug.Conn.get_req_header(conn, "http-referer")
        assert ["Fermix"] = Plug.Conn.get_req_header(conn, "x-title")

        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        assert %{"model" => "spacexai/grok-4.7", "max_tokens" => 1} = Jason.decode!(raw)
        Plug.Conn.send_resp(conn, 200, ~s({"id":"gen-1"}))
      end

      assert {:ok, %{provider: :vercel, model: "spacexai/grok-4.7"}} =
               Doctor.probe_provider(:vercel, req_options: [plug: plug])
    end

    test "probes the catalog default when no model is chosen" do
      put_provider(:vercel, api_key: "vck-key")

      plug = fn conn -> Plug.Conn.send_resp(conn, 200, ~s({"id":"gen-1"})) end

      assert {:ok, %{provider: :vercel, model: "anthropic/claude-sonnet-4.6"}} =
               Doctor.probe_provider(:vercel, req_options: [plug: plug])
    end

    test "classifies a 401 as auth_scope_mismatch with a Vercel AI Gateway hint" do
      put_provider(:vercel, api_key: "vck-bad")

      plug = fn conn ->
        Plug.Conn.send_resp(conn, 401, ~s({"error":{"type":"authentication_error"}}))
      end

      assert {:error, {:auth_scope_mismatch, "ai-gateway.vercel.sh API key", hint}} =
               Doctor.probe_provider(:vercel, req_options: [plug: plug])

      assert hint =~ "Vercel AI Gateway API key rejected"

      assert hint =~
               "(Vercel also refuses a team that has to add a payment method before it can spend)"
    end

    # No credit left answers 402. It keeps the generic server_error kind every
    # provider's non-auth status takes, as Venice's does.
    test "reports a 402 out-of-credit account as a server error carrying the status" do
      put_provider(:vercel, api_key: "vck-broke")

      plug = fn conn -> Plug.Conn.send_resp(conn, 402, "{}") end

      assert {:error, {:server_error, 402, _message}} =
               Doctor.probe_provider(:vercel, req_options: [plug: plug])
    end

    test "reports missing api_key as misconfigured" do
      put_provider(:vercel, [])

      assert {:error, {:misconfigured, message}} = Doctor.probe_provider(:vercel)
      assert message =~ "vercel provider has no api_key"
    end
  end

  describe "probe_provider/2 — :ollama" do
    test "probes /v1 keyless and accepts when /api/show reports a healthy num_ctx" do
      put_provider(:ollama, base_url: "http://localhost:11434/v1", default_model: "qwen3:32b")

      plug = fn conn ->
        case conn.request_path do
          "/v1/chat/completions" ->
            assert [] = Plug.Conn.get_req_header(conn, "authorization")
            Plug.Conn.send_resp(conn, 200, ~s({"id":"local"}))

          "/api/show" ->
            body =
              Jason.encode!(%{
                "parameters" => "num_ctx 131072",
                "model_info" => %{"qwen3.context_length" => 131_072}
              })

            conn
            |> Plug.Conn.put_resp_header("content-type", "application/json")
            |> Plug.Conn.send_resp(200, body)
        end
      end

      assert {:ok, %{provider: :ollama, model: "qwen3:32b"}} =
               Doctor.probe_provider(:ollama, req_options: [plug: plug])
    end

    test "fails loud when the served num_ctx undercuts the catalog window" do
      put_provider(:ollama, base_url: "http://localhost:11434/v1", default_model: "qwen3:32b")

      plug = fn conn ->
        case conn.request_path do
          "/v1/chat/completions" ->
            Plug.Conn.send_resp(conn, 200, ~s({"id":"local"}))

          "/api/show" ->
            conn
            |> Plug.Conn.put_resp_header("content-type", "application/json")
            |> Plug.Conn.send_resp(200, Jason.encode!(%{"parameters" => "num_ctx 4096"}))
        end
      end

      assert {:error, {:misconfigured, message}} =
               Doctor.probe_provider(:ollama, req_options: [plug: plug])

      assert message =~ "num_ctx=4096"
      assert message =~ "OLLAMA_CONTEXT_LENGTH"
    end

    test "an unreachable /api/show is inconclusive — the chat probe decides" do
      put_provider(:ollama, base_url: "http://localhost:11434/v1", default_model: "qwen3:32b")

      plug = fn conn ->
        case conn.request_path do
          "/v1/chat/completions" -> Plug.Conn.send_resp(conn, 200, ~s({"id":"local"}))
          "/api/show" -> Plug.Conn.send_resp(conn, 404, "no native api")
        end
      end

      assert {:ok, %{provider: :ollama}} =
               Doctor.probe_provider(:ollama, req_options: [plug: plug])
    end

    test "maps a 404 model error to an `ollama pull` hint" do
      put_provider(:ollama, base_url: "http://localhost:11434/v1", default_model: "missing:7b")

      plug = fn conn -> Plug.Conn.send_resp(conn, 404, ~s({"error":"model not found"})) end

      assert {:error, {:misconfigured, message}} =
               Doctor.probe_provider(:ollama, req_options: [plug: plug])

      assert message =~ "ollama pull missing:7b"
    end

    test "reports a missing base_url as misconfigured (explicit opt-in)" do
      put_provider(:ollama, [])

      assert {:error, {:misconfigured, message}} = Doctor.probe_provider(:ollama)
      assert message =~ "no base_url configured"
    end
  end

  # M57 §7.4: OpenAI Codex signs in with ChatGPT, so its probe is one tiny turn
  # through the route and the adapter, and a distinct line for each standing
  # the person can act on. The sign-in's standing is injected, so no auth store
  # is read.
  describe "probe_provider/2 — :openai_codex" do
    @plan_surface "OpenAI Codex"

    defp signed_in(_opts), do: :ok

    defp chatgpt_probe(plug, extra \\ []) do
      Doctor.probe_provider(
        :openai_codex,
        Keyword.merge(
          [
            chatgpt_route_status: &signed_in/1,
            access_token: "plan-token",
            req_options: [plug: plug]
          ],
          extra
        )
      )
    end

    defp sse(body) do
      fn conn ->
        conn
        |> Plug.Conn.put_resp_header("content-type", "text/event-stream")
        |> Plug.Conn.send_resp(200, body)
      end
    end

    defp completed_sse do
      Enum.map_join(
        [
          %{
            "type" => "response.output_item.done",
            "output_index" => 0,
            "item" => %{
              "type" => "message",
              "content" => [%{"type" => "output_text", "text" => "OK"}]
            }
          },
          %{
            "type" => "response.completed",
            "response" => %{"usage" => %{"input_tokens" => 3, "output_tokens" => 1}}
          }
        ],
        fn event -> "data: " <> Jason.encode!(event) <> "\n\n" end
      )
    end

    defp refusal(status, code) do
      fn conn ->
        Plug.Conn.send_resp(
          conn,
          status,
          Jason.encode!(%{"error" => %{"code" => code, "message" => "refused"}})
        )
      end
    end

    test "ok: a completed turn through the adapter, bearer only, the model the route runs" do
      put_provider(:openai_codex, default_model: "gpt-6.1-sol")

      plug = fn conn ->
        assert conn.request_path == "/v1/responses"
        assert ["Bearer plan-token"] = Plug.Conn.get_req_header(conn, "authorization")
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        decoded = Jason.decode!(body)
        assert decoded["model"] == "gpt-6.1-sol"
        assert decoded["store"] == false
        assert decoded["stream"] == true
        refute Map.has_key?(decoded, "max_output_tokens")
        sse(completed_sse()).(conn)
      end

      assert {:ok, %{provider: :openai_codex, model: "gpt-6.1-sol", latency_ms: ms}} =
               chatgpt_probe(plug)

      assert is_integer(ms)
    end

    for reason <- [:not_signed_in, :plan_usage_off, :reconnect_needed] do
      test "#{reason} is its own line, without a request" do
        reason = unquote(reason)
        put_provider(:openai_codex, default_model: "gpt-6.1-sol")
        plug = fn _conn -> flunk("the probe must not call ChatGPT") end

        assert chatgpt_probe(plug, chatgpt_route_status: fn [] -> {:error, reason} end) ==
                 {:error, {:misconfigured, ChatGPT.failure_sentence(reason)}}
      end
    end

    test "no chosen model is its own line, without a request" do
      plug = fn _conn -> flunk("the probe must not call ChatGPT") end

      assert {:error, {:misconfigured, line}} = chatgpt_probe(plug)
      assert line =~ "No OpenAI Codex model is chosen yet"
    end

    test "a revoked connection (401 after the refresh) asks for a new sign-in" do
      put_provider(:openai_codex, default_model: "gpt-6.1-sol")

      assert chatgpt_probe(refusal(401, "subscription_sharing_invalid_user")) ==
               {:error,
                {:auth_scope_mismatch, @plan_surface,
                 "Your ChatGPT connection needs to be renewed. Sign in again."}}
    end

    test "an ineligible account is its own line" do
      put_provider(:openai_codex, default_model: "gpt-6.1-sol")

      assert {:error, {:auth_scope_mismatch, @plan_surface, line}} =
               chatgpt_probe(refusal(403, "subscription_sharing_user_not_eligible"))

      assert line =~ "can't use its plan in Fermix"
    end

    test "an unsupported route is its own line" do
      put_provider(:openai_codex, default_model: "gpt-6.1-sol")

      assert {:error, {:auth_scope_mismatch, @plan_surface, line}} =
               chatgpt_probe(refusal(403, "subscription_sharing_route_not_supported"))

      assert line == "ChatGPT plan usage does not cover this request type."
    end

    test "the usage limit is its own line, before the stream and mid-stream" do
      put_provider(:openai_codex, default_model: "gpt-6.1-sol")

      mid_stream =
        sse(
          "data: " <>
            Jason.encode!(%{
              "type" => "response.failed",
              "response" => %{"error" => %{"code" => "subscription_sharing_usage_limit_exceeded"}}
            }) <> "\n\n"
        )

      for plug <- [refusal(429, "subscription_sharing_usage_limit_exceeded"), mid_stream] do
        assert {:error, {:misconfigured, line}} = chatgpt_probe(plug)
        assert line =~ "usage limit for Fermix is reached"
        assert line =~ "https://chatgpt.com/settings/usage"
      end
    end

    test "any other refusal reports its status" do
      put_provider(:openai_codex, default_model: "gpt-6.1-sol")

      assert {:error, {:server_error, 500, _message}} =
               chatgpt_probe(fn conn -> Plug.Conn.send_resp(conn, 500, "{}") end)
    end

    test "the probe is one provider call through the adapter's emitter" do
      put_provider(:openai_codex, default_model: "gpt-6.1-sol")
      test_pid = self()
      handler_id = "doctor-codex-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:fermix, :provider, :call],
        fn _event, _measurements, metadata, _config ->
          if self() == test_pid, do: send(test_pid, {:call, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      assert {:ok, _probe} = chatgpt_probe(sse(completed_sse()))
      assert_receive {:call, %{provider: :openai_codex, agent: "doctor", status: :ok}}
      refute_receive {:call, _metadata}, 50
    end
  end

  describe "probe_active/1" do
    test "dispatches to the active provider" do
      put_provider(:anthropic, api_key: "sk-ant-test")
      set_active(:anthropic)

      plug = fn conn -> Plug.Conn.send_resp(conn, 200, "{}") end

      assert {:ok, %{provider: :anthropic}} =
               Doctor.probe_active(req_options: [plug: plug])
    end
  end

  describe "compaction_report/0" do
    test "reports threshold, active route context window, and trigger token count" do
      Application.put_env(:fermix_core, :compaction, enabled: true, threshold: 0.8)
      put_provider(:anthropic, default_model: "claude-haiku-4-5")
      set_active(:anthropic)

      report = Doctor.compaction_report()

      assert report.enabled == true
      assert report.threshold == 0.8
      assert report.provider == :anthropic
      assert report.model == "claude-haiku-4-5"
      assert report.context_window == 200_000
      assert report.compact_at_tokens == 160_000

      assert %{provider: :openai, model: "gpt-5.5", context_window: 1_050_000} in report.catalog
    end

    test "a model with a compaction ceiling reports the ceiling as the trigger" do
      Application.put_env(:fermix_core, :compaction, enabled: true, threshold: 0.8)
      put_provider(:anthropic, default_model: "claude-sonnet-4-6")
      set_active(:anthropic)

      report = Doctor.compaction_report()

      assert report.context_window == 1_000_000
      assert report.compact_at_tokens == 400_000
    end
  end

  describe "command_owner_report/0" do
    test "reports per-channel owner and allowlist configuration" do
      Application.put_env(:fermix_channels, :telegram,
        enabled: true,
        owner_user_id: "111",
        command_allowlist: ["222", "333"]
      )

      Application.put_env(:fermix_channels, :signal, enabled: true)
      Application.put_env(:fermix_channels, :mobile, enabled: true)

      Application.put_env(:fermix_channels, :imessage,
        enabled: true,
        owner_user_id: "+15551234567",
        command_allowlist: ["friend@example.com"]
      )

      report = Doctor.command_owner_report()

      assert %{
               channel: :imessage,
               enabled: true,
               owner_user_id: "+15551234567",
               sole_allowed_id?: false,
               command_allowlist: ["friend@example.com"]
             } in report

      assert %{
               channel: :telegram,
               enabled: true,
               owner_user_id: "111",
               sole_allowed_id?: false,
               command_allowlist: ["222", "333"]
             } in report

      assert %{
               channel: :signal,
               enabled: true,
               owner_user_id: nil,
               sole_allowed_id?: false,
               command_allowlist: []
             } in report

      assert %{
               channel: :mobile,
               enabled: true,
               owner_user_id: nil,
               sole_allowed_id?: false,
               command_allowlist: []
             } in report
    end

    # The gateway trusts only an explicit `owner_user_id`. A sole allow-listed id
    # is most likely the owner, yet it chats at guest trust, so the report names
    # the owner the gateway trusts and flags that sole id apart.
    test "reports the explicit owner and flags a sole allow-listed id apart" do
      Application.put_env(:fermix_channels, :whatsapp,
        enabled: true,
        allowed_sender_ids: ["+15550001111"]
      )

      Application.put_env(:fermix_channels, :discord,
        enabled: true,
        owner_user_id: "42",
        allowed_user_ids: ["42", "43"]
      )

      report = Doctor.command_owner_report()

      assert %{
               channel: :whatsapp,
               enabled: true,
               owner_user_id: nil,
               sole_allowed_id?: true,
               command_allowlist: []
             } in report

      assert %{
               channel: :discord,
               enabled: true,
               owner_user_id: "42",
               sole_allowed_id?: false,
               command_allowlist: []
             } in report
    end
  end

  describe "probe_channels/1" do
    test "probes enabled registry channels and skips disabled channels" do
      Application.put_env(:fermix_channels, :channel_registry, [
        %{
          name: "healthy",
          config_key: :healthy_channel,
          adapter: HealthyChannel,
          remote?: true,
          transport: :webhook,
          child: nil
        },
        %{
          name: "disabled",
          config_key: :disabled_channel,
          adapter: DisabledChannel,
          remote?: true,
          transport: :webhook,
          child: nil
        }
      ])

      Application.put_env(:fermix_channels, :healthy_channel, enabled: true)
      Application.put_env(:fermix_channels, :disabled_channel, enabled: false)

      assert [
               %{
                 channel: :healthy_channel,
                 name: "healthy",
                 status: :ok,
                 detail: "healthy channel ok"
               }
             ] = Doctor.probe_channels(test_pid: self())

      assert_received {:channel_health_checked, :healthy}
      refute_received {:channel_health_checked, :disabled}
    end

    # A local-operator transport (ACP) has no remote service to call, so it is
    # not a live-probe target at all — its liveness is the daemon-side listener,
    # which `fermix doctor`'s own acp check reads over the control socket.
    test "skips an enabled local-operator transport instead of warning about it" do
      Application.put_env(:fermix_channels, :channel_registry, [
        %{
          name: "local",
          config_key: :local_channel,
          adapter: HealthyChannel,
          remote?: true,
          trust: :local_operator,
          transport: :gateway,
          child: nil
        }
      ])

      Application.put_env(:fermix_channels, :local_channel, enabled: true)
      on_exit(fn -> Application.delete_env(:fermix_channels, :local_channel) end)

      assert Doctor.probe_channels(test_pid: self()) == []
      refute_received {:channel_health_checked, :healthy}
    end

    # `fermix doctor --full` runs in a tree-less CLI VM. `Channels.Mobile`'s
    # health check `GenServer.call`s daemon-only named processes, so probing it
    # here red-fails a healthy host with a phantom `listener_unavailable`. The
    # real registry is used deliberately: the exemption has to survive a
    # registry edit, not just a fixture.
    test "excludes the daemon-owned mobile listener from live channel probes" do
      Application.delete_env(:fermix_channels, :channel_registry)

      for channel <- [:telegram, :whatsapp, :discord, :slack, :signal, :acp] do
        Application.put_env(:fermix_channels, channel, enabled: false)
      end

      Application.put_env(:fermix_channels, :mobile, enabled: true)

      refute Process.whereis(FermixChannels.Mobile.Listener)
      refute Enum.any?(Doctor.channel_probe_specs(), &(&1.config_key == :mobile))
      assert Doctor.probe_channels(test_pid: self()) == []
    end
  end

  defmodule DraftCapableAdapter do
    def stream_capability, do: :draft_edit
  end

  defmodule NoStreamAdapter do
  end

  describe "streaming_config_report/0" do
    test "pairs each configured channel's streaming opt-in with its capability" do
      Application.put_env(:fermix_channels, :channel_registry, [
        %{
          name: "drafty",
          config_key: :drafty_channel,
          adapter: DraftCapableAdapter,
          remote?: true,
          transport: :webhook,
          child: nil
        },
        %{
          name: "plain",
          config_key: :plain_channel,
          adapter: NoStreamAdapter,
          remote?: true,
          transport: :webhook,
          child: nil
        },
        %{
          name: "unconfigured",
          config_key: :unconfigured_channel,
          adapter: NoStreamAdapter,
          remote?: true,
          transport: :webhook,
          child: nil
        }
      ])

      Application.put_env(:fermix_channels, :drafty_channel, streaming: "draft")
      Application.put_env(:fermix_channels, :plain_channel, streaming: "draft")

      on_exit(fn ->
        Application.delete_env(:fermix_channels, :channel_registry)
        Application.delete_env(:fermix_channels, :drafty_channel)
        Application.delete_env(:fermix_channels, :plain_channel)
      end)

      report = Doctor.streaming_config_report()

      assert %{
               channel: :drafty_channel,
               name: "drafty",
               streaming: "draft",
               derived: "draft",
               explicit?: true,
               capability: :draft_edit
             } in report

      assert %{
               channel: :plain_channel,
               name: "plain",
               streaming: "draft",
               derived: "block",
               explicit?: true,
               capability: :none
             } in report

      refute Enum.any?(report, &(&1.channel == :unconfigured_channel))
    end

    test "an unset streaming key reports the capability-derived default" do
      Application.put_env(:fermix_channels, :channel_registry, [
        %{
          name: "drafty",
          config_key: :drafty_channel,
          adapter: DraftCapableAdapter,
          remote?: true,
          transport: :webhook,
          child: nil
        },
        %{
          name: "plain",
          config_key: :plain_channel,
          adapter: NoStreamAdapter,
          remote?: true,
          transport: :webhook,
          child: nil
        }
      ])

      # Configured, but neither sets `streaming` — exactly what a fresh install
      # and every upgrader's config.toml look like.
      Application.put_env(:fermix_channels, :drafty_channel, enabled: true)
      Application.put_env(:fermix_channels, :plain_channel, enabled: true)

      on_exit(fn ->
        Application.delete_env(:fermix_channels, :channel_registry)
        Application.delete_env(:fermix_channels, :drafty_channel)
        Application.delete_env(:fermix_channels, :plain_channel)
      end)

      report = Doctor.streaming_config_report()

      assert %{channel: :drafty_channel, streaming: "draft", capability: :draft_edit} =
               Enum.find(report, &(&1.channel == :drafty_channel))

      assert %{channel: :plain_channel, streaming: "block", capability: :none} =
               Enum.find(report, &(&1.channel == :plain_channel))
    end
  end

  describe "network errors" do
    test "returns network error tuple on transport failure" do
      put_provider(:openai, api_key: "sk-test")

      adapter = fn req ->
        {req, %Req.TransportError{reason: :econnrefused}}
      end

      assert {:error, {:network, %Req.TransportError{reason: :econnrefused}}} =
               Doctor.probe_provider(:openai, req_options: [adapter: adapter])
    end

    test "provider probes cap inherited request timeouts" do
      put_provider(:openai, api_key: "sk-test")
      test_pid = self()

      adapter = fn req ->
        send(test_pid, {:probe_timeout, req.options[:receive_timeout]})
        {req, %Req.Response{status: 200, body: %{}}}
      end

      assert {:ok, %{provider: :openai}} =
               Doctor.probe_provider(:openai,
                 req_options: [adapter: adapter, receive_timeout: 60_000]
               )

      assert_received {:probe_timeout, 5_000}
    end
  end

  describe "web_search_report/1" do
    test "offline reports the duckduckgo default with no credential required" do
      put_web_search([])

      report = Doctor.web_search_report()

      assert report.backend == :duckduckgo
      assert report.credential_present? == true
      refute Map.has_key?(report, :probe_result)
    end

    test "offline reports a keyed backend credential as present when set" do
      put_web_search(backend: :tavily, tavily_api_key: "tvly-secret")

      assert %{backend: :tavily, credential_present?: true} = Doctor.web_search_report()
    end

    test "offline reports a keyed backend credential as missing without a key" do
      put_web_search(backend: :tavily)

      assert %{backend: :tavily, credential_present?: false} = Doctor.web_search_report()
    end

    test "offline never reaches the network" do
      id = unique_plug(self())
      put_web_search(backend: :tavily, tavily_api_key: "tvly-secret")

      Doctor.web_search_report(
        req_options: [plug: {Req.Test, id}],
        net_resolver: public_resolver()
      )

      refute_received :web_search_probe_request
    end

    test "--full runs a live probe for the keyless backend" do
      id = stub_duckduckgo()
      put_web_search([])

      report =
        Doctor.web_search_report(
          full: true,
          req_options: [plug: {Req.Test, id}],
          net_resolver: public_resolver()
        )

      assert report.backend == :duckduckgo
      assert report.credential_present? == true
      assert report.probe_result == :ok
      assert report.result_count == 1
    end

    test "--full maps a keyed backend auth failure to :auth_failed" do
      id = stub_status(401)
      put_web_search(backend: :tavily, tavily_api_key: "tvly-secret")

      report =
        Doctor.web_search_report(
          full: true,
          req_options: [plug: {Req.Test, id}],
          net_resolver: public_resolver()
        )

      assert report.probe_result == :auth_failed
      assert report.result_count == 0
    end

    test "--full skips the probe when the credential is missing" do
      id = unique_plug(self())
      put_web_search(backend: :tavily)

      report =
        Doctor.web_search_report(
          full: true,
          req_options: [plug: {Req.Test, id}],
          net_resolver: public_resolver()
        )

      assert report.credential_present? == false
      refute Map.has_key?(report, :probe_result)
      refute_received :web_search_probe_request
    end

    test "--full maps a probe network failure to :network without crashing" do
      id = stub_status(200)
      put_web_search(backend: :tavily, tavily_api_key: "tvly-secret")

      report =
        Doctor.web_search_report(
          full: true,
          req_options: [plug: {Req.Test, id}],
          net_resolver: private_resolver()
        )

      assert report.probe_result == :network
      assert report.result_count == 0
    end
  end

  # Builds by what they carry (M72 §14.1): the Mac app's engine has the Apple
  # Maps helper; a Linux package has none.
  @mac_app %{profile: :app_engine, os: :darwin}
  @linux %{profile: :linux_package_cli, os: :linux}
  @brew_mac %{profile: :standalone_cli, os: :darwin}

  # Brave as the Linux build's default (`host: @linux`) unless a case names
  # another build or backend; M72 §14.1 made the backend the build's.
  describe "place_search_report/1 (M31 §14.3)" do
    test "offline reports the backend, the Brave key, the active web backend, and advertisement" do
      put_web_search(backend: :duckduckgo, brave_api_key: "brave-secret")

      report = Doctor.place_search_report(host: @linux)

      assert report.backend == :brave
      assert report.backend_source == :build_default
      assert report.web_backend == :duckduckgo
      assert report.credential_present? == true
      assert report.ready == :ok
      assert report.advertised? == true
      refute Map.has_key?(report, :probe_result)
    end

    test "offline reports a missing key as hidden" do
      put_web_search(backend: :duckduckgo)

      report = Doctor.place_search_report(host: @linux)

      assert report.credential_present? == false
      assert {:error, "auth_failed: missing Brave API key"} = report.ready
      assert report.advertised? == false
    end

    test "offline treats an unresolved @keyring sentinel as missing" do
      put_web_search(brave_api_key: "@keyring")

      assert %{credential_present?: false, advertised?: false} =
               Doctor.place_search_report(host: @linux)
    end

    test "offline never reaches the network" do
      id = unique_place_plug(self())
      put_web_search(brave_api_key: "brave-secret")

      Doctor.place_search_report(
        host: @linux,
        req_options: [plug: {Req.Test, id}],
        net_resolver: place_resolver()
      )

      refute_received {:place_probe_request, _query}
    end

    test "in the Mac app with nothing set, the backend is Apple Maps, ready with its helper and no key" do
      put_web_search(backend: :duckduckgo)

      report = Doctor.place_search_report(host: @mac_app, apple_maps: [helper_path: "/bin/sh"])

      assert report.backend == :apple_maps
      assert report.backend_source == :build_default
      assert report.credential_present? == false
      assert report.ready == :ok
      assert report.advertised? == true
    end

    test "Apple Maps without its helper, or on a build without one, is not ready and says why" do
      put_web_search(backend: :duckduckgo)

      missing =
        Doctor.place_search_report(
          host: @mac_app,
          apple_maps: [helper_path: "/nonexistent/fermix-maps"]
        )

      assert {:error, "provider_error: the Apple Maps helper (fermix-maps) is missing" <> _} =
               missing.ready

      refute missing.advertised?

      Application.put_env(:fermix_core, :tools,
        web_search: [backend: :duckduckgo],
        place_search: [backend: "apple_maps"]
      )

      off_mac = Doctor.place_search_report(host: @linux, apple_maps: [helper_path: "/bin/sh"])

      assert off_mac.backend == :apple_maps
      assert off_mac.backend_source == :configured

      assert {:error, "provider_error: this build (the Linux package) carries no Apple Maps" <> _} =
               off_mac.ready

      brew = Doctor.place_search_report(host: @brew_mac, apple_maps: [helper_path: "/bin/sh"])

      assert {:error, reason} = brew.ready
      assert reason =~ "the standalone Fermix that Homebrew installs"
    end

    test "Homebrew on a Mac defaults to Brave, the build's default, and asks for its key" do
      put_web_search(backend: :duckduckgo)

      report = Doctor.place_search_report(host: @brew_mac, apple_maps: [helper_path: "/bin/sh"])

      assert report.backend == :brave
      assert report.backend_source == :build_default
      assert {:error, "auth_failed: missing Brave API key"} = report.ready
      refute report.advertised?
    end

    test "--full on Apple Maps runs one free search through the helper, never Brave" do
      id = unique_place_plug(self())
      put_web_search(brave_api_key: "brave-secret")
      helper = apple_probe_helper(%{"places" => [apple_probe_place(), apple_probe_place()]})

      report =
        Doctor.place_search_report(
          full: true,
          host: @mac_app,
          apple_maps: [helper_path: helper],
          req_options: [plug: {Req.Test, id}],
          net_resolver: place_resolver()
        )

      assert report.probe_result == :ok
      assert report.result_count == 1
      refute_received {:place_probe_request, _query}
    end

    test "--full on Apple Maps names a throttle independently" do
      put_web_search([])
      helper = apple_probe_helper(%{"error" => %{"message" => "GEOErrorDomain -3"}}, 66)

      report =
        Doctor.place_search_report(full: true, host: @mac_app, apple_maps: [helper_path: helper])

      assert report.probe_result == :rate_limited
      assert report.probe_error =~ "rate_limited"
    end

    test "--full probes the place endpoint once with the fixed query and count 1" do
      id = unique_place_plug(self())
      put_web_search(brave_api_key: "brave-secret")

      report =
        Doctor.place_search_report(
          full: true,
          host: @linux,
          req_options: [plug: {Req.Test, id}],
          net_resolver: place_resolver()
        )

      assert report.probe_result == :ok
      assert report.result_count == 1

      assert_received {:place_probe_request, query}
      assert query["count"] == "1"
      assert query["q"] != ""
      refute Map.has_key?(query, "latitude")
      refute Map.has_key?(query, "longitude")
      refute Map.has_key?(query, "location")
      refute_received {:place_probe_request, _second}
    end

    test "--full names an auth failure independently" do
      id = place_status_plug(401)
      put_web_search(brave_api_key: "brave-secret")

      report = full_place_report(id)

      assert report.probe_result == :auth_failed
      assert report.result_count == 0
    end

    test "--full names a rate limit independently" do
      id = place_status_plug(429)
      put_web_search(brave_api_key: "brave-secret")

      assert %{probe_result: :rate_limited} = full_place_report(id)
      assert_received {:probe_slept, 1_000}
    end

    test "--full names a key whose plan has no place search" do
      id = :"place_probe_plan_#{System.unique_integer([:positive])}"

      Req.Test.stub(id, fn conn ->
        place_json(conn, 400, %{
          "type" => "ErrorResponse",
          "error" => %{
            "code" => "OPTION_NOT_IN_PLAN",
            "detail" => "The option is not included in the plan.",
            "status" => 400
          }
        })
      end)

      put_web_search(brave_api_key: "brave-secret")

      assert %{probe_result: :plan_excludes_place_search} = full_place_report(id)
    end

    test "--full names a schema change independently" do
      id = place_body_plug("{\"unexpected\":true}")
      put_web_search(brave_api_key: "brave-secret")

      assert %{probe_result: :parser_changed} = full_place_report(id)
    end

    test "--full names a provider status independently" do
      id = place_status_plug(503)
      put_web_search(brave_api_key: "brave-secret")

      assert %{probe_result: :provider_error} = full_place_report(id)
    end

    test "--full names a transport failure independently" do
      id = unique_place_plug(self())
      put_web_search(brave_api_key: "brave-secret")

      report =
        Doctor.place_search_report(
          full: true,
          host: @linux,
          req_options: [plug: {Req.Test, id}],
          net_resolver: private_place_resolver()
        )

      assert report.probe_result == :network
      refute_received {:place_probe_request, _query}
    end

    test "--full skips the probe when no Brave key is configured" do
      id = unique_place_plug(self())
      put_web_search(backend: :duckduckgo)

      report =
        Doctor.place_search_report(
          full: true,
          host: @linux,
          req_options: [plug: {Req.Test, id}],
          net_resolver: place_resolver()
        )

      assert report.credential_present? == false
      refute Map.has_key?(report, :probe_result)
      refute_received {:place_probe_request, _query}
    end
  end

  describe "image_report/1 (M15)" do
    test "reports :unconfigured when no generate_image block is set" do
      Application.put_env(:fermix_core, :tools, [])

      assert %{status: :unconfigured} = Doctor.image_report()
    end

    test "reports the configured backend with a present credential (google)" do
      put_generate_image(backend: "google", google_api_key: "gm-secret")

      assert %{status: :configured, backend: :google_image, credential_present?: true} =
               Doctor.image_report()
    end

    test "reports a missing credential without crashing (google)" do
      put_generate_image(backend: "google")

      assert %{status: :configured, backend: :google_image, credential_present?: false} =
               Doctor.image_report()
    end

    test "reuses the openai provider key through the api_key seam (openai)" do
      put_generate_image(backend: "openai", api_key: "sk-image")

      assert %{status: :configured, backend: :openai_image, credential_present?: true} =
               Doctor.image_report()
    end

    test "reports an unknown backend as a config error" do
      put_generate_image(backend: "midjourney")

      assert %{status: :error, error: error} = Doctor.image_report()
      assert error =~ "Unknown"
    end

    test "reports a missing backend selection as a config error" do
      put_generate_image(model: "gpt-image-2")

      assert %{status: :error, error: error} = Doctor.image_report()
      assert error =~ "no configured backend"
    end

    test "never reaches the network (offline credential check only)" do
      put_generate_image(backend: "openai", api_key: "sk-image")

      Doctor.image_report()

      refute_received :web_search_probe_request
    end
  end

  describe "transcription_report/1 (M21)" do
    setup do
      transcription = Application.get_env(:fermix_core, :transcription, [])
      providers = Application.get_env(:fermix_core, :providers, [])

      on_exit(fn ->
        Application.put_env(:fermix_core, :transcription, transcription)
        Application.put_env(:fermix_core, :providers, providers)
      end)

      # Establish a clean baseline: no reused provider keys unless a test sets one.
      Application.put_env(:fermix_core, :providers, [])
      :ok
    end

    test "reports the configured deepgram backend with a present deepgram_api_key" do
      put_transcription(backend: "deepgram", deepgram_api_key: "dg-secret")

      assert %{status: :configured, backend: :deepgram, credential_present?: true} =
               Doctor.transcription_report()
    end

    test "reports a missing credential without crashing (deepgram)" do
      put_transcription(backend: "deepgram")

      assert %{status: :configured, backend: :deepgram, credential_present?: false} =
               Doctor.transcription_report()
    end

    test "reuses the openai provider key for the openai backend" do
      put_transcription(backend: "openai")
      Application.put_env(:fermix_core, :providers, openai: [api_key: "sk-openai"])

      assert %{status: :configured, backend: :openai, credential_present?: true} =
               Doctor.transcription_report()
    end

    test "the transcription openai_api_key override alone configures the openai backend" do
      # No reused chat key, but the transcription-specific slot resolves.
      put_transcription(backend: "openai", openai_api_key: "sk-transcription")

      assert %{status: :configured, backend: :openai, credential_present?: true} =
               Doctor.transcription_report()
    end

    test "the transcription xai_api_key override alone configures the xai backend" do
      put_transcription(backend: "xai", xai_api_key: "xai-transcription")

      assert %{status: :configured, backend: :xai, credential_present?: true} =
               Doctor.transcription_report()
    end

    test "reports an unknown backend as a config error" do
      put_transcription(backend: "vosk")

      assert %{status: :error, error: error} = Doctor.transcription_report()
      assert error =~ "Unknown"
    end

    test "reports a missing backend selection as a config error" do
      put_transcription([])

      assert %{status: :error, error: error} = Doctor.transcription_report()
      assert error =~ "no configured backend"
    end
  end

  describe "transcription_report/1 on-device backend (M21 Phase 2b)" do
    setup do
      transcription = Application.get_env(:fermix_core, :transcription, [])
      plugins = Application.get_env(:fermix_core, :plugins, [])
      fermix_home = System.get_env("FERMIX_HOME")
      home = FermixTestSupport.SafeRm.make_tmp_dir!("doctor-local-stt")

      System.put_env("FERMIX_HOME", home)
      Application.put_env(:fermix_core, :plugins, [])
      put_transcription(backend: "local")

      on_exit(fn ->
        Application.put_env(:fermix_core, :transcription, transcription)
        Application.put_env(:fermix_core, :plugins, plugins)
        restore_fermix_home(fermix_home)
        FermixTestSupport.SafeRm.rm_rf!(home)
      end)

      %{home: home}
    end

    test "a build with no pinned release says so instead of telling the operator to install" do
      assert %{
               status: :needs_install,
               backend: :local,
               missing: :no_release_pinned,
               remedy: remedy
             } =
               Doctor.transcription_report(releases: %{})

      assert remedy == SttInstaller.error_message(:no_release_pinned)
      refute remedy =~ "dev_local"
    end

    test "with a release pinned, a missing sidecar is an ordinary install" do
      assert %{status: :needs_install, missing: :sidecar_not_installed, remedy: remedy} =
               Doctor.transcription_report(releases: FermixTestSupport.SttPins.for_this_host())

      assert remedy == "Speech on your computer is not installed. Install it in Voice settings."
    end

    test "an installed sidecar without the Speech language's pack names the pack", ctx do
      install_fake_stt_sidecar(ctx.home)

      assert %{status: :needs_install, missing: :pack_not_installed, remedy: remedy} =
               Doctor.transcription_report()

      assert remedy =~ "Speech language's pack"
    end

    test "both halves installed reports the on-device backend as configured", ctx do
      install_fake_stt_sidecar(ctx.home)
      install_fake_stt_pack()

      assert %{status: :configured, backend: :local, credential_present?: true} =
               Doctor.transcription_report()
    end
  end

  describe "meetings_report/1 (M21 Phase 3)" do
    setup do
      meetings = Application.get_env(:fermix_core, :meetings, [])
      plugins = Application.get_env(:fermix_core, :plugins, [])
      fermix_home = System.get_env("FERMIX_HOME")
      home = FermixTestSupport.SafeRm.make_tmp_dir!("doctor-meetings")

      System.put_env("FERMIX_HOME", home)
      Application.put_env(:fermix_core, :plugins, [])

      on_exit(fn ->
        Application.put_env(:fermix_core, :meetings, meetings)
        Application.put_env(:fermix_core, :plugins, plugins)
        restore_fermix_home(fermix_home)
        FermixTestSupport.SafeRm.rm_rf!(home)
      end)

      %{home: home}
    end

    test "reports the subsystem as disabled without touching the sidecar" do
      Application.put_env(:fermix_core, :meetings, enabled: false)

      assert %{status: :disabled} == Doctor.meetings_report()
    end

    test "enabled with no usable lane names the one thing to do" do
      Application.put_env(:fermix_core, :meetings, enabled: true)

      # Bind the pin from the installer instead of restating the tag: what this
      # proves is that the report RENDERS the canonical pin, and a second literal
      # here only goes stale (silently red) on the next meetbot bump.
      pinned_tag = FermixCore.Meetings.SidecarInstaller.pinned_tag()

      assert %{
               status: :enabled,
               ready?: false,
               sidecar_installed?: false,
               browser_installed?: false,
               browser_note: nil,
               pinned_tag: ^pinned_tag,
               profile: :absent,
               rtms_configured?: false,
               remedy: remedy
             } = Doctor.meetings_report()

      # A release is pinned now, so the honest fix is to install from the setup
      # card, not to build a dev_local binary.
      assert remedy =~ "fermix setup"
    end

    test "an absent profile warns that Meet joins are denied until the bot signs in" do
      Application.put_env(:fermix_core, :meetings, enabled: true)

      assert %{profile: :absent, profile_note: note} = Doctor.meetings_report()

      assert note =~ "not signed in"
      assert note =~ "sign the bot account in"
    end

    test "a complete Zoom credential set makes the subsystem ready with no remedy" do
      Application.put_env(:fermix_core, :meetings,
        enabled: true,
        zoom_account_id: "acct",
        zoom_client_id: "client",
        zoom_client_secret: "secret",
        zoom_ws_subscription_id: "sub"
      )

      assert %{ready?: true, rtms_configured?: true, remedy: nil} = Doctor.meetings_report()
    end

    test "an installed sidecar with a profile but no sign-in is reported not signed in", ctx do
      Application.put_env(:fermix_core, :meetings, enabled: true)
      install_fake_meetbot_sidecar(ctx.home)
      :ok = FermixCore.Meetings.SidecarInstaller.mark_browser_installed()
      File.mkdir_p!(FermixCore.Meetings.SidecarInstaller.profile_dir())

      assert %{
               ready?: true,
               sidecar_installed?: true,
               profile: :not_signed_in,
               profile_note: note,
               remedy: nil
             } = Doctor.meetings_report()

      assert note =~ "not signed in"
    end

    test "a completed sign-in reports the Meet lane as ready to use", ctx do
      Application.put_env(:fermix_core, :meetings, enabled: true)
      install_fake_meetbot_sidecar(ctx.home)
      profile = FermixCore.Meetings.SidecarInstaller.profile_dir()
      File.mkdir_p!(profile)
      File.write!(Path.join(profile, "Cookies"), "x")
      :ok = FermixCore.Meetings.SidecarInstaller.mark_signed_in()

      assert %{profile: :signed_in, profile_note: note} = Doctor.meetings_report()
      assert note =~ "signed in ✓"
    end

    # A sidecar with no browser cannot place a Meet bot, so it is not a usable
    # lane and the remedy has to be the browser rather than "install the
    # sidecar" the operator already did.
    test "an installed sidecar without its browser warns the browser is missing", ctx do
      Application.put_env(:fermix_core, :meetings, enabled: true)
      install_fake_meetbot_sidecar(ctx.home)

      assert %{
               ready?: false,
               sidecar_installed?: true,
               browser_installed?: false,
               browser_note: note,
               remedy: remedy
             } = Doctor.meetings_report()

      assert note =~ "browser not installed"
      assert note =~ "Google Meet can't launch"
      assert remedy =~ "browser not installed"
    end

    test "an installed sidecar with its browser marker reports no browser warning", ctx do
      Application.put_env(:fermix_core, :meetings, enabled: true)
      install_fake_meetbot_sidecar(ctx.home)
      :ok = FermixCore.Meetings.SidecarInstaller.mark_browser_installed()

      assert %{browser_installed?: true, browser_note: nil} = Doctor.meetings_report()
    end

    # M97 D24: an Always On server cannot run Google Meet, so it is never told
    # to install the notetaker, its browser, or to sign the bot in: it is told
    # Google Meet's sentence, which says what Zoom does there.
    test "on an Always On server with no Zoom it names Google Meet's sentence, not a setup step" do
      Application.put_env(:fermix_core, :meetings, enabled: true)
      server = [always_on_server: true]
      sentence = FermixCore.Meetings.meet_unavailable_sentence(false)

      assert %{ready?: false, remedy: ^sentence, profile_note: ^sentence, browser_note: nil} =
               Doctor.meetings_report(server)

      refute sentence =~ "Zoom meetings work on your server."
    end

    test "on an Always On server a half-installed notetaker asks for nothing", ctx do
      Application.put_env(:fermix_core, :meetings, enabled: true)
      install_fake_meetbot_sidecar(ctx.home)
      sentence = FermixCore.Meetings.meet_unavailable_sentence(false)

      assert %{remedy: ^sentence, browser_note: nil, profile_note: ^sentence} =
               Doctor.meetings_report(always_on_server: true)
    end

    test "on an Always On server with Zoom it is ready, and Google Meet says it works there" do
      Application.put_env(:fermix_core, :meetings,
        enabled: true,
        zoom_account_id: "acct",
        zoom_client_id: "client",
        zoom_client_secret: "secret",
        zoom_ws_subscription_id: "sub"
      )

      sentence = FermixCore.Meetings.meet_unavailable_sentence(true)
      assert sentence =~ "Zoom meetings work on your server."

      assert %{ready?: true, remedy: nil, profile_note: ^sentence} =
               Doctor.meetings_report(always_on_server: true)
    end
  end

  defp install_fake_stt_sidecar(home) do
    {:ok, target} = FermixCore.Transcription.Local.SidecarInstaller.target()
    dev_local = Path.join(home, "dev-local")
    binary = Path.join([dev_local, "stt_sidecar", "bin", target, "fermix-stt"])

    write_executable!(binary)
    Application.put_env(:fermix_core, :plugins, dev_local: dev_local)
  end

  defp install_fake_meetbot_sidecar(home) do
    {:ok, target} = FermixCore.Meetings.SidecarInstaller.target()
    dev_local = Path.join(home, "dev-local")
    binary = Path.join([dev_local, "meetbot_sidecar", "bin", target, "fermix-meetbot"])

    write_executable!(binary)
    Application.put_env(:fermix_core, :plugins, dev_local: dev_local)
  end

  # Presence, not content: the doctor never runs either sidecar, so an empty
  # executable file is a faithful stand-in for an installed one.
  defp write_executable!(path) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "")
    File.chmod!(path, 0o755)
  end

  defp install_fake_stt_pack do
    dir = Packs.dir("en-ru-uk")
    File.mkdir_p!(dir)
    for file <- ~w(model.tzf silero_vad.onnx), do: File.write!(Path.join(dir, file), "")
  end

  defp restore_fermix_home(nil), do: System.delete_env("FERMIX_HOME")
  defp restore_fermix_home(value), do: System.put_env("FERMIX_HOME", value)

  defp put_transcription(config) do
    Application.put_env(:fermix_core, :transcription, config)
  end

  defp put_web_search(config) do
    Application.put_env(:fermix_core, :tools, web_search: config)
  end

  defp put_generate_image(config) do
    Application.put_env(:fermix_core, :tools, generate_image: config)
  end

  defp private_resolver do
    fn "api.tavily.com" -> {:ok, [{10, 0, 0, 1}]} end
  end

  defp unique_plug(test_pid) do
    id = :"web_search_probe_#{System.unique_integer([:positive])}"

    Req.Test.stub(id, fn conn ->
      send(test_pid, :web_search_probe_request)
      Plug.Conn.send_resp(conn, 200, "{}")
    end)

    id
  end

  defp stub_status(status) do
    id = :"web_search_status_#{System.unique_integer([:positive])}"

    Req.Test.stub(id, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, "{}")
    end)

    id
  end

  defp stub_duckduckgo do
    id = :"web_search_ddg_#{System.unique_integer([:positive])}"

    Req.Test.stub(id, fn conn ->
      Plug.Conn.send_resp(conn, 200, ddg_fixture())
    end)

    id
  end

  defp ddg_fixture do
    """
    <html><body>
      <div class="result">
        <h2 class="result__title">
          <a class="result__a" href="https://example.com/fermix">Fermix</a>
        </h2>
        <a class="result__snippet">Elixir agent platform.</a>
      </div>
    </body></html>
    """
  end

  defp public_resolver do
    fn
      "api.tavily.com" -> {:ok, [{93, 184, 216, 34}]}
      "html.duckduckgo.com" -> {:ok, [{52, 149, 246, 39}]}
    end
  end

  # A 429's one retry waits out Brave's window: the probe's pacer runs on a
  # clock only its waits move, and each wait is told to the test, never slept,
  # so the window it waits out is the one the 429 set, whatever the runner's load.
  defp full_place_report(id) do
    test_pid = self()
    clock = start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: make_ref()))

    Doctor.place_search_report(
      full: true,
      host: @linux,
      req_options: [plug: {Req.Test, id}],
      net_resolver: place_resolver(),
      place_search_now_ms: fn -> Agent.get(clock, & &1) end,
      place_search_sleep: fn ms ->
        Agent.update(clock, &(&1 + ms))
        send(test_pid, {:probe_slept, ms})
        :ok
      end
    )
  end

  # A shell script standing in for `fermix-maps`: it reads the one request line
  # and prints the canned object.
  defp apple_probe_helper(stdout, status \\ 0) do
    dir = FermixTestSupport.SafeRm.make_tmp_dir!("doctor-apple-maps")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(dir) end)
    path = Path.join(dir, "fermix-maps")
    File.write!(Path.join(dir, "stdout"), Jason.encode!(stdout))

    File.write!(path, """
    #!/bin/sh
    IFS= read -r line
    cat '#{Path.join(dir, "stdout")}'
    exit #{status}
    """)

    File.chmod!(path, 0o755)
    path
  end

  defp apple_probe_place do
    %{
      "name" => "Tour Eiffel",
      "latitude" => 48.8584,
      "longitude" => 2.2945,
      "identifier" => "I6E2A1C0F00000001",
      "category" => "MKPOICategoryLandmark"
    }
  end

  # Reports the query params back to the test so the probe's shape (one call,
  # count 1, no anchor) is asserted on the wire rather than trusted.
  defp unique_place_plug(test_pid) do
    id = :"place_probe_#{System.unique_integer([:positive])}"

    Req.Test.stub(id, fn conn ->
      send(test_pid, {:place_probe_request, URI.decode_query(conn.query_string)})
      place_json(conn, 200, %{"results" => [place_probe_fixture()]})
    end)

    id
  end

  defp place_status_plug(status) do
    id = :"place_probe_status_#{System.unique_integer([:positive])}"

    Req.Test.stub(id, fn conn -> place_json(conn, status, %{"error" => "nope"}) end)

    id
  end

  defp place_body_plug(body) do
    id = :"place_probe_body_#{System.unique_integer([:positive])}"

    Req.Test.stub(id, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(200, body)
    end)

    id
  end

  # A title plus one HTTPS page — the minimum the place parser retains.
  defp place_probe_fixture do
    %{"title" => "Eiffel Tower", "url" => "https://toureiffel.example/visit"}
  end

  defp place_json(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.resp(status, Jason.encode!(body))
  end

  defp place_resolver do
    fn "api.search.brave.com" -> {:ok, [{93, 184, 216, 34}]} end
  end

  defp private_place_resolver do
    fn "api.search.brave.com" -> {:ok, [{10, 0, 0, 1}]} end
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)

  describe "stale_token_profiles/0" do
    setup do
      previous_home = System.get_env("FERMIX_HOME")
      home = FermixTestSupport.SafeRm.make_tmp_dir!("doctor-stale-tokens")
      System.put_env("FERMIX_HOME", home)

      on_exit(fn ->
        case previous_home do
          nil -> System.delete_env("FERMIX_HOME")
          value -> System.put_env("FERMIX_HOME", value)
        end

        FermixTestSupport.SafeRm.rm_rf!(home)
      end)

      %{home: home}
    end

    test "returns only the stale profile names, sorted" do
      :ok = Store.write("xai_oauth", token_entry(-7200))
      :ok = Store.write("chatgpt", token_entry(-7200))
      :ok = Store.write("github:primary", token_entry(-7200))
      :ok = Store.write("gmail:primary", token_entry(3600))

      assert {:ok, ["chatgpt", "github:primary", "xai_oauth"]} = Doctor.stale_token_profiles()
    end

    # OpenAI Codex now signs in under the `chatgpt` profile, so an old
    # Codex-client grant left under the provider id is read by nothing: it is
    # not reported as stale, and the sweep leaves it in auth.json.
    test "a leftover entry under a provider id is not reported, and is kept" do
      :ok = Store.write("openai_codex", token_entry(-7200))
      :ok = Store.write("anthropic_oauth", token_entry(-7200))

      assert {:ok, ["anthropic_oauth"]} = Doctor.stale_token_profiles()
      assert {:ok, %{tokens: %{access_token: "at"}}} = Store.read("openai_codex")
    end

    # An MCP server's grant is refreshed when its server next connects, and its
    # row says when it needs a sign-in (M74 E5), so it is not a stale profile.
    test "an MCP server's grant is not reported" do
      :ok = Store.write(Store.mcp_profile("linear"), token_entry(-7200))
      :ok = Store.write("xai_oauth", token_entry(-7200))

      assert {:ok, ["xai_oauth"]} = Doctor.stale_token_profiles()
    end

    test "propagates a read error instead of swallowing it", %{home: home} do
      File.write!(Path.join(home, "auth.json"), "{ not json")

      assert {:error, {:invalid_json, _}} = Doctor.stale_token_profiles()
    end
  end

  defp token_entry(expires_in_seconds) do
    %{
      auth_mode: "oauth2",
      provider: "google",
      tokens: %{access_token: "at", refresh_token: "rt"},
      expires_at: DateTime.add(DateTime.utc_now(), expires_in_seconds, :second),
      last_refresh: nil,
      status: "ready"
    }
  end
end
