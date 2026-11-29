defmodule FermixCore.PhoneCalls.OpenAILive.TransportTest do
  @moduledoc """
  GPT-Live's transport turns the seam's create request into GPT-Live's own:
  the wire exemplar's request, put the seam's way, makes exactly the
  exemplar's create body (`test/fixtures/phone_calls/gpt_live_wire.json`, the
  file the eval runners' simulated endpoint is held to as well). Pure, but for
  one refusal, which is decided before anything could be sent and is pointed
  at a loopback port nothing listens on regardless. Every value is invented.
  """

  use ExUnit.Case, async: true

  alias FermixCore.Net.Egress
  alias FermixCore.PhoneCalls.CarrierProfile
  alias FermixCore.PhoneCalls.OpenAILive
  alias FermixCore.PhoneCalls.OpenAILive.Transport

  @fixture Path.expand("../../../fixtures/phone_calls/gpt_live_wire.json", __DIR__)
  @external_resource @fixture
  @wire @fixture |> File.read!() |> Jason.decode!()
  @nowhere [
    base_url: "http://127.0.0.1:9",
    ws_base_url: "ws://127.0.0.1:9",
    egress: Egress.new([])
  ]

  # The exemplar request as the worker hands it to a transport.
  defp neutral(raw) do
    %{
      api_key: raw["api_key"],
      model: raw["model"],
      voice: raw["voice"],
      instructions: raw["instructions"],
      context: for(%{"content" => [%{"text" => text}]} <- raw["input"], do: text),
      destination: raw["destination"],
      caller_number: raw["trunk"]["caller_number"],
      sip_username: raw["trunk"]["username"],
      sip_password: raw["trunk"]["password"],
      session_id: "phone_call_pc_0a1b2c3d4e5f",
      parent_session: "main-invented-0094"
    }
  end

  # The seam's telemetry identifiers are for a transport whose engine calls
  # a model provider itself: GPT-Live's create carries neither.
  # Readiness's two questions (`CallTransport.route/1`, `phone_helper?/1`):
  # the sideband, a WebSocket, must be dialed directly, and OpenAI carries the
  # call, so no phone helper is needed.
  test "readiness asks of it the sideband's route and no phone helper" do
    proxy = "http://proxy.invented.test:3128"

    assert Transport.route(egress: Egress.new(proxy: proxy)) ==
             {:error, {:not_sent, :proxy_unsupported_transport}}

    assert Transport.route(egress: Egress.new(proxy: proxy, proxy_bypass: ["api.openai.com"])) ==
             :ok

    assert Transport.route(@nowhere) == :ok
    assert Transport.phone_helper?(sip_helper_path: "/nonexistent/fermix-invented/fermix-sip")
  end

  test "the seam's request makes exactly the exemplar's create body" do
    request = neutral(@wire["create"]["request"])

    assert OpenAILive.create_body(Transport.create_request(request)) ==
             @wire["create"]["body"]

    refute inspect(Transport.create_request(request)) =~ "phone_call_pc_0a1b2c3d4e5f"
    refute inspect(Transport.create_request(request)) =~ "main-invented-0094"
  end

  test "each context text is one developer message; the trunk is the Telnyx connection" do
    request = %{
      neutral(@wire["create"]["request"])
      | context: ["Call brief. Objective: x.", "How the call opens: greet them."]
    }

    created = Transport.create_request(request)

    assert created.input == [
             %{
               "type" => "message",
               "role" => "developer",
               "content" => [%{"type" => "input_text", "text" => "Call brief. Objective: x."}]
             },
             %{
               "type" => "message",
               "role" => "developer",
               "content" => [
                 %{"type" => "input_text", "text" => "How the call opens: greet them."}
               ]
             }
           ]

    %{host: host, port: port} = CarrierProfile.signalling_address()
    assert {host, port} == {"sip.telnyx.com", 5061}

    assert created.trunk == %{
             provider_url: "sips:sip.telnyx.com:5061",
             username: request.sip_username,
             password: request.sip_password,
             caller_number: request.caller_number
           }
  end

  test "a value the request lacks stays absent, and the create refuses it before sending" do
    request = neutral(@wire["create"]["request"])

    assert {:error, {:not_sent, {:invalid, :username}}} =
             Transport.create_session(Map.delete(request, :sip_username), @nowhere)

    assert {:error, {:not_sent, {:invalid, :input}}} =
             Transport.create_session(Map.delete(request, :context), @nowhere)
  end
end
