defmodule FermixCore.Realtime.OpenAILiveRtc.ProtocolContractTest do
  # The fermix-webrtc helper protocol's export (`fermix_core/priv/webrtc_helper`)
  # never drifts from the codec: the helper repository vendors it byte for
  # byte, so a drift here builds the helper against a contract the daemon does
  # not speak. Every valid fixture is what its sender writes, every invalid one
  # is refused by the side that reads it, and the daemon writes none of the
  # invalid ops.
  use ExUnit.Case, async: true

  alias FermixCore.Realtime.OpenAILiveRtc.Protocol

  @dir Path.expand("../../../../priv/webrtc_helper", __DIR__)
  @fixtures Path.join(@dir, "fixtures")
  @invalid Path.join(@fixtures, "invalid")

  setup_all do
    %{
      doc: File.read!(Path.join(@dir, "PROTOCOL.md")),
      fixtures: read_fixtures(@fixtures),
      invalid: read_fixtures(@invalid)
    }
  end

  defp read_fixtures(dir) do
    for name <- File.ls!(dir), String.ends_with?(name, ".json"), into: %{} do
      {name, File.read!(Path.join(dir, name))}
    end
  end

  test "PROTOCOL.md declares the codec's protocol version and bounds", %{doc: doc} do
    assert doc =~ "`protocol_version`, currently **#{Protocol.protocol_version()}**"
    assert doc =~ "A line is at most 256 KiB (262,144 bytes"
    assert Protocol.max_line_bytes() == 262_144
    assert doc =~ "is at most **256,000 bytes** so written"
    assert Protocol.max_payload_bytes() == 256_000
  end

  test "every fixture is one newline-terminated line holding an event or an op", ctx do
    for {name, contents} <- Map.merge(ctx.fixtures, ctx.invalid) do
      line = String.trim_trailing(contents, "\n")
      assert String.ends_with?(contents, "\n") and not String.contains?(line, "\n"), name
    end

    for {name, _contents} <- ctx.fixtures do
      frame = Jason.decode!(line(ctx.fixtures, name))
      assert Map.has_key?(frame, "event") != Map.has_key?(frame, "op"), name
    end
  end

  test "every event fixture decodes to what it says", ctx do
    silence = Base.encode64(:binary.copy(<<0>>, 960))

    expected = %{
      "hello.json" => {:hello, "0.1.0"},
      "offer.json" => {:offer, sdp(ctx, "offer.json")},
      "connected.json" => :connected,
      "received.json" =>
        {:received,
         %{
           "type" => "session.output_transcript.delta",
           "start_ms" => 5_200,
           "end_ms" => 5_400,
           "delta" => "It says",
           "event_id" => "event_InventedTranscript01"
         }},
      "received_closed.json" =>
        {:received,
         %{
           "type" => "session.closed",
           "event_id" => "event_InventedClosed01",
           "reason" => "close_requested"
         }},
      "received_started.json" =>
        {:received,
         %{
           "type" => "session.started",
           "event_id" => "event_InventedStarted01",
           "session" => %{"id" => "live_InventedSession01", "model" => "gpt-live-1.2"}
         }},
      "audio_heard.json" => {:audio, silence},
      "failed_answer_refused.json" => {:failed, :answer_refused, "the answer refuses the video"},
      "failed_audio_codec_failed.json" =>
        {:failed, :audio_codec_failed,
         "a packet OpenAI sent does not decode: reading an Opus packet: it holds no frame"},
      "failed_bad_event.json" => {:failed, :bad_event, "OpenAI sent a binary message"},
      "failed_channel_closed.json" =>
        {:failed, :channel_closed, "OpenAI closed the event channel"},
      "failed_connect_timeout.json" =>
        {:failed, :connect_timeout, "not connected within 10s of the answer"},
      "failed_connection_lost.json" =>
        {:failed, :connection_lost, "nothing arrived from OpenAI for 8s"},
      "failed_dtls_failed.json" =>
        {:failed, :dtls_failed,
         "the DTLS handshake failed, or OpenAI's certificate does not match the answer's " <>
           "fingerprint"},
      "failed_encoder_failed.json" =>
        {:failed, :encoder_failed, "VideoToolbox did not encode a frame: status -12902"},
      "failed_ice_failed.json" => {:failed, :ice_failed, "no candidate pair answered within 8s"},
      "failed_no_detail.json" => {:failed, :channel_closed, nil},
      "log.json" => {:log, :warn, "nothing has arrived from OpenAI for 3s"},
      "log_info.json" => {:log, :info, "packets are arriving from OpenAI again"},
      "error.json" => {:error, :bad_request, "audio before connected"},
      "error_internal.json" => {:error, :internal, "the session failed: an invented fault"}
    }

    assert Enum.sort(Map.keys(expected)) == Enum.sort(fixture_names(ctx.fixtures, "event"))

    for {name, event} <- expected do
      assert Protocol.decode_event(line(ctx.fixtures, name)) == {:ok, event}, name
    end
  end

  test "every op fixture is exactly what the codec writes for its values", ctx do
    picture = Jason.decode!(line(ctx.fixtures, "picture.json"))
    mic = Jason.decode!(line(ctx.fixtures, "audio_mic.json"))

    # The payload as it was written, its members in their order: the codec
    # carries a payload object as it is handed one.
    {:ok, %{"payload" => payload}} =
      Jason.decode(line(ctx.fixtures, "send.json"), objects: :ordered_objects)
      |> then(fn {:ok, object} -> {:ok, Map.new(object.values)} end)

    written = %{
      "open.json" => Protocol.open(true),
      "open_audio_only.json" => Protocol.open(false),
      "answer.json" => Protocol.answer(sdp(ctx, "answer.json")),
      "send.json" => Protocol.send(payload),
      "send_close.json" => Protocol.send(%{"type" => "session.close"}),
      "audio_mic.json" => Protocol.audio(Base.decode64!(mic["pcm"])),
      "picture.json" => Protocol.picture(Base.decode64!(picture["jpeg"]), 64, 48),
      "picture_off.json" => {:ok, Protocol.picture_off()},
      "close.json" => {:ok, Protocol.close()}
    }

    assert Enum.sort(Map.keys(written)) == Enum.sort(fixture_names(ctx.fixtures, "op"))

    for {name, {:ok, line}} <- written do
      assert IO.iodata_to_binary(line) == Map.fetch!(ctx.fixtures, name), name
    end
  end

  test "the fixtures cover exactly the events and ops the codec knows", ctx do
    assert names(ctx.fixtures, "event") == MapSet.new(Protocol.events())
    assert names(ctx.fixtures, "op") == MapSet.new(Protocol.ops())
  end

  test "PROTOCOL.md's tables name exactly the events and ops the codec knows", %{doc: doc} do
    rows = ~r/^\| `([a-z_]+)` \|/m |> Regex.scan(doc, capture: :all_but_first) |> List.flatten()

    assert Enum.sort(rows) == Enum.sort(Protocol.events() ++ Protocol.ops())
  end

  test "every failure reason is defined in PROTOCOL.md and has a fixture", ctx do
    for reason <- Protocol.failure_reasons() do
      assert ctx.doc =~ "`#{reason}` (", Atom.to_string(reason)
    end

    reasons =
      for {name, _contents} <- ctx.fixtures,
          {:ok, {:failed, reason, _detail}} <- [Protocol.decode_event(line(ctx.fixtures, name))],
          into: MapSet.new(),
          do: reason

    assert reasons == MapSet.new(Protocol.failure_reasons())
  end

  test "every example in PROTOCOL.md names an event or an op the codec knows", %{doc: doc} do
    examples =
      ~r/```json\n(.*?)```/s
      |> Regex.scan(doc, capture: :all_but_first)
      |> Enum.flat_map(fn [block] -> String.split(block, "\n", trim: true) end)

    assert length(examples) == 16

    for example <- examples do
      [_whole, key, name] = Regex.run(~r/\A\{"(event|op)":"([a-z_]+)"/, example)
      known = if key == "event", do: Protocol.events(), else: Protocol.ops()
      assert name in known, example
    end
  end

  test "the codec refuses every invalid line the helper could send", ctx do
    for {name, contents} <- ctx.invalid do
      line = String.trim_trailing(contents, "\n")
      assert {:error, _reason} = Protocol.decode_event(line), name
    end
  end

  # The daemon writes ops, so an invalid op is held off by what the codec will
  # write: from each fixture's own values it either refuses or writes another
  # line, never the invalid one.
  test "the codec writes none of the invalid ops", ctx do
    ops =
      for {name, contents} <- ctx.invalid,
          not String.starts_with?(contents, ~s({"event")),
          do: name

    assert length(ops) == 22

    for name <- ops do
      contents = Map.fetch!(ctx.invalid, name)

      case written(Jason.decode!(contents)) do
        {:ok, line} -> refute IO.iodata_to_binary(line) == contents, name
        {:error, _refused} -> :ok
      end
    end
  end

  test "an op with a value the helper would refuse is refused, naming the field" do
    jpeg =
      Base.decode64!(Jason.decode!(File.read!(Path.join(@fixtures, "picture.json")))["jpeg"])

    assert Protocol.picture(jpeg, 48, 64) == {:error, {:invalid, :width}}
    assert Protocol.picture(jpeg, 64, 47) == {:error, {:invalid, :height}}
    assert Protocol.picture(<<0x89, "PNG">>, 1, 1) == {:error, {:invalid, :jpeg}}

    assert Protocol.picture(:binary.copy(<<0xFF, 0xD8, 0xFF>>, 20_481), 1, 1) ==
             {:error, {:invalid, :jpeg}}

    assert Protocol.audio(<<>>) == {:error, {:invalid, :pcm}}
    assert Protocol.audio(<<1, 2, 3>>) == {:error, {:invalid, :pcm}}
    assert {:ok, _line} = Protocol.audio(:binary.copy(<<0>>, 16_384))
    assert Protocol.audio(:binary.copy(<<0>>, 16_386)) == {:error, {:invalid, :pcm}}

    assert Protocol.answer("") == {:error, {:invalid, :sdp}}
    assert Protocol.answer(:binary.copy("v", 65_537)) == {:error, {:invalid, :sdp}}
    assert Protocol.open("yes") == {:error, {:invalid, :video}}
    assert Protocol.send([%{"type" => "session.close"}]) == {:error, {:invalid, :payload}}

    assert Protocol.send(%{"type" => "session.thinking.append", "content" => big(256_000)}) ==
             {:error, {:invalid, :payload}}
  end

  test "a received payload past its bound is refused" do
    payload =
      Jason.encode!(%{"type" => "session.output_transcript.delta", "delta" => big(256_000)})

    line = ~s({"event":"received","payload":) <> payload <> "}"

    assert byte_size(line) <= Protocol.max_line_bytes()
    assert Protocol.decode_event(line) == {:error, {:invalid_field, :received, :payload}}
  end

  defp big(bytes), do: :binary.copy("x", bytes)

  defp written(%{"op" => "open"} = frame), do: Protocol.open(frame["video"])
  defp written(%{"op" => "answer"} = frame), do: Protocol.answer(frame["sdp"])
  defp written(%{"op" => "send"} = frame), do: Protocol.send(frame["payload"])

  defp written(%{"op" => "audio"} = frame) do
    with {:ok, pcm} <- base64(frame["pcm"]), do: Protocol.audio(pcm)
  end

  defp written(%{"op" => "picture"} = frame) do
    with {:ok, jpeg} <- base64(frame["jpeg"]),
         do: Protocol.picture(jpeg, frame["width"], frame["height"])
  end

  defp written(%{"op" => "picture_off"}), do: {:ok, Protocol.picture_off()}
  defp written(%{"op" => "close"}), do: {:ok, Protocol.close()}
  defp written(_not_an_op_the_codec_has), do: {:error, :no_such_op}

  # The codec writes canonical base64 itself, so text that is not is no line of its.
  defp base64(text) when is_binary(text) do
    case Base.decode64(text) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:error, :not_base64}
    end
  end

  defp base64(_text), do: {:error, :not_base64}

  defp sdp(ctx, name), do: Jason.decode!(line(ctx.fixtures, name))["sdp"]

  defp line(fixtures, name), do: fixtures |> Map.fetch!(name) |> String.trim_trailing("\n")

  defp fixture_names(fixtures, key) do
    for {name, _contents} <- fixtures,
        Map.has_key?(Jason.decode!(line(fixtures, name)), key),
        do: name
  end

  defp names(fixtures, key) do
    MapSet.new(fixture_names(fixtures, key), fn name ->
      Jason.decode!(line(fixtures, name))[key]
    end)
  end
end
