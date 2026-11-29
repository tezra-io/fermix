defmodule FermixCore.PhoneCalls.PhoneLeg.ProtocolContractTest do
  # The helper protocol's export (`fermix_core/priv/sip_helper`) never drifts
  # from the codec: the fermix-sip repository vendors it byte for byte, so a
  # drift here builds the helper against a contract the daemon does not speak.
  use ExUnit.Case, async: true

  alias FermixCore.PhoneCalls.PhoneLeg.Dial
  alias FermixCore.PhoneCalls.PhoneLeg.Protocol

  @dir Path.expand("../../../../priv/sip_helper", __DIR__)
  @fixtures Path.join(@dir, "fixtures")
  @silence Base.encode64(:binary.copy(<<0xFF>>, 160))

  setup_all do
    fixtures =
      for name <- File.ls!(@fixtures), String.ends_with?(name, ".json"), into: %{} do
        {name, File.read!(Path.join(@fixtures, name))}
      end

    %{doc: File.read!(Path.join(@dir, "PROTOCOL.md")), fixtures: fixtures}
  end

  test "PROTOCOL.md declares the codec's protocol version and line bound", %{doc: doc} do
    assert doc =~ "`protocol_version`, currently **#{Protocol.protocol_version()}**"
    assert doc =~ "A line is at most 64 KiB"
    assert Protocol.max_line_bytes() == 64 * 1024
  end

  # The bounds the document states for the dial's credentials are the
  # connection's one rule (`CarrierProfile.check_credential/2`), which the
  # codec holds the dial to.
  test "PROTOCOL.md states the credential bounds the codec holds", %{doc: doc} do
    assert doc =~ "`username` (1 to 256 bytes)"
    assert doc =~ "`password` (1 to 4,096 bytes)"
    assert doc =~ "`host` a DNS name or an IPv4 address"

    base = %Dial{
      server: %{host: "sip.telnyx.com", port: 5061},
      destination: "+12125550100",
      caller_number: "+14155550100",
      username: "owner-connection",
      password: "invented-connection-password",
      max_call_ms: 660_000
    }

    assert {:ok, _line} = Protocol.dial(%{base | username: String.duplicate("u", 256)})

    assert {:error, {:invalid, :username}} =
             Protocol.dial(%{base | username: String.duplicate("u", 257)})

    assert {:ok, _line} = Protocol.dial(%{base | password: String.duplicate("p", 4_096)})

    assert {:error, {:invalid, :password}} =
             Protocol.dial(%{base | password: String.duplicate("p", 4_097)})
  end

  # `trying`'s call id is what the worker records as the row's carrier call
  # id: the codec takes exactly what the ledger's rule takes, within the
  # protocol's own bound.
  test "PROTOCOL.md states the call id's shape, the one the ledger keeps", %{doc: doc} do
    assert doc =~
             "`call_id` is the request's SIP `Call-ID`, 1 to 255 bytes of printable ASCII " <>
               "with no space"

    for {call_id, ok?} <- [
          {"3c1f0a4e@sip.example.net", true},
          {String.duplicate("c", 255), true},
          {"with space", false},
          {"tab\tid", false},
          {"café", false},
          {"", false}
        ] do
      line = Jason.encode!(%{"event" => "trying", "call_id" => call_id})
      assert match?({:ok, {:trying, ^call_id}}, Protocol.decode_event(line)) == ok?, call_id
    end
  end

  test "every fixture is one newline-terminated line holding an event or an op", ctx do
    for {name, contents} <- ctx.fixtures do
      line = String.trim_trailing(contents, "\n")
      assert String.ends_with?(contents, "\n") and not String.contains?(line, "\n"), name
      frame = Jason.decode!(line)
      assert Map.has_key?(frame, "event") != Map.has_key?(frame, "op"), name
    end
  end

  test "every event fixture decodes to what it says", ctx do
    expected = %{
      "hello.json" => {:hello, 1, "0.1.0"},
      "trying.json" => {:trying, "3c1f0a4e7b2d4c1e9a5f6b7c8d9e0f1a"},
      "ringing.json" => :ringing,
      "answered.json" => :answered,
      "audio_heard.json" => {:audio, @silence},
      "key_sent.json" => {:key_sent, "k1"},
      "key_failed.json" => {:key_failed, "k2", :not_negotiated},
      "no_media.json" => :no_media,
      "failed_rejected.json" =>
        {:failed,
         %{
           sent: true,
           status: 403,
           reason: :rejected,
           detail: "Caller Origination Number is Invalid D35"
         }},
      "failed_media_not_agreed.json" =>
        {:failed,
         %{
           sent: true,
           status: nil,
           reason: :media_not_agreed,
           detail: "the carrier's answer offers no PCMU audio"
         }},
      "failed_unreachable.json" =>
        {:failed,
         %{
           sent: false,
           status: nil,
           reason: :unreachable,
           detail: "the carrier's address did not answer"
         }},
      "ended_remote.json" => {:ended, %{by: :remote, acknowledged: true, duration_ms: 183_400}},
      "ended_local.json" => {:ended, %{by: :local, acknowledged: true, duration_ms: 0}},
      "log.json" => {:log, :warn, "the carrier sent a session refresh; answered"},
      "error.json" => {:error, :bad_request, "audio before answered"}
    }

    assert Enum.sort(Map.keys(expected)) == Enum.sort(fixture_names(ctx, "event"))

    for {name, event} <- expected do
      assert Protocol.decode_event(line(ctx, name)) == {:ok, event}, name
    end
  end

  test "every op fixture is exactly what the codec writes for its values", ctx do
    written = %{
      "dial.json" =>
        Protocol.dial(%Dial{
          server: %{host: "sip.telnyx.com", port: 5061},
          stun: %{host: "stun.telnyx.com", port: 3478},
          destination: "+12125550100",
          caller_number: "+14155550100",
          username: "owner-connection",
          password: "invented-connection-password",
          max_call_ms: 660_000
        }),
      "dial_stand_in.json" =>
        Protocol.dial(%Dial{
          server: %{
            host: "127.0.0.1",
            port: 15_061,
            roots_pem:
              "-----BEGIN CERTIFICATE-----\nMIIBinventedstandinroot\n-----END CERTIFICATE-----\n"
          },
          destination: "+12125550100",
          caller_number: "+14155550100",
          username: "stand-in",
          password: "invented-stand-in-password",
          max_call_ms: 60_000
        }),
      "audio_play.json" => Protocol.audio(@silence),
      "clear.json" => {:ok, Protocol.clear()},
      "key.json" => Protocol.key("k1", "5"),
      "hangup.json" => {:ok, Protocol.hangup()}
    }

    assert Enum.sort(Map.keys(written)) == Enum.sort(fixture_names(ctx, "op"))

    for {name, {:ok, line}} <- written do
      assert IO.iodata_to_binary(line) == Map.fetch!(ctx.fixtures, name), name
    end
  end

  test "the fixtures cover exactly the events and ops the codec knows", ctx do
    assert names(ctx, "event") == MapSet.new(Protocol.events())
    assert names(ctx, "op") == MapSet.new(Protocol.ops())
  end

  test "PROTOCOL.md's tables name exactly the events and ops the codec knows", %{doc: doc} do
    rows = ~r/^\| `([a-z_]+)` \|/m |> Regex.scan(doc, capture: :all_but_first) |> List.flatten()

    assert Enum.sort(rows) == Enum.sort(Protocol.events() ++ Protocol.ops())
  end

  test "every example in PROTOCOL.md is a fixture, and every fixture an example", ctx do
    examples =
      ~r/```json\n(.*?)```/s
      |> Regex.scan(ctx.doc, capture: :all_but_first)
      |> Enum.flat_map(fn [block] -> String.split(block, "\n", trim: true) end)

    assert Enum.sort(examples) ==
             ctx.fixtures |> Map.keys() |> Enum.map(&line(ctx, &1)) |> Enum.sort()
  end

  defp line(ctx, name), do: ctx.fixtures |> Map.fetch!(name) |> String.trim_trailing("\n")

  defp fixture_names(ctx, key) do
    for {name, _contents} <- ctx.fixtures,
        Map.has_key?(Jason.decode!(line(ctx, name)), key),
        do: name
  end

  defp names(ctx, key) do
    MapSet.new(fixture_names(ctx, key), fn name -> Jason.decode!(line(ctx, name))[key] end)
  end
end
