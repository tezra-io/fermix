defmodule FermixCore.Realtime.ProtocolTest do
  use ExUnit.Case, async: true

  alias FermixCore.Realtime.Config
  alias FermixCore.Realtime.Protocol

  test "decodes allowed client events" do
    config = Config.normalize([])

    assert {:ok, %{type: "call_start", payload: %{}}} =
             Protocol.decode_client_event(~s({"type":"call_start"}), config)

    assert {:ok, %{type: "interrupt", payload: %{}}} =
             Protocol.decode_client_event(~s({"type":"interrupt"}), config)

    assert {:ok, %{type: "interrupt", payload: %{"audio_end_ms" => 1_500}}} =
             Protocol.decode_client_event(
               ~s({"type":"interrupt","audio_end_ms":1500}),
               config
             )

    assert {:ok, %{type: "mute", payload: %{"enabled" => true}}} =
             Protocol.decode_client_event(~s({"type":"mute","enabled":true}), config)

    assert {:ok, %{type: "call_stop", payload: %{}}} =
             Protocol.decode_client_event(~s({"type":"call_stop"}), config)
  end

  test "decodes client_hello with a positive-integer protocol_version" do
    config = Config.normalize([])

    assert {:ok, %{type: "client_hello", payload: %{"protocol_version" => 1}}} =
             Protocol.decode_client_event(
               ~s({"type":"client_hello","protocol_version":1}),
               config
             )
  end

  test "rejects a client_hello without a valid protocol_version" do
    config = Config.normalize([])

    assert {:error, :missing_protocol_version} =
             Protocol.decode_client_event(~s({"type":"client_hello"}), config)

    assert {:error, :invalid_protocol_version} =
             Protocol.decode_client_event(
               ~s({"type":"client_hello","protocol_version":0}),
               config
             )

    assert {:error, :invalid_protocol_version} =
             Protocol.decode_client_event(
               ~s({"type":"client_hello","protocol_version":"1"}),
               config
             )
  end

  test "negotiate accepts the supported range and names the side that must update" do
    {min, max} = Protocol.supported_version_range()

    assert :ok = Protocol.negotiate(min)
    assert :ok = Protocol.negotiate(max)
    assert {:error, :client_too_old} = Protocol.negotiate(min - 1)
    assert {:error, :client_too_new} = Protocol.negotiate(max + 1)
  end

  # Every adapter that speaks this wire answers `client_hello` with this one
  # reply: the Unix socket and the phone's call channel alike.
  test "hello_reply answers a version in range with server_hello and refuses the rest" do
    {min, max} = Protocol.supported_version_range()

    assert Protocol.hello_reply(max) ==
             {:ok, %{type: "server_hello", min_version: min, max_version: max}}

    assert Protocol.hello_reply(max + 1) ==
             {:error,
              %{
                type: "error",
                reason: "unsupported_protocol_version",
                direction: "client_too_new",
                client_version: max + 1,
                min_version: min,
                max_version: max
              }}

    assert {:error, %{direction: "client_too_old", client_version: 0}} = Protocol.hello_reply(0)
  end

  test "exposes the version and event catalog as the source of truth" do
    assert Protocol.protocol_version() == 7
    assert Protocol.supported_version_range() == {1, 7}
    assert "client_hello" in Protocol.client_events()
    assert "server_hello" in Protocol.server_events()
  end

  test "v2 adds the Live client and server events without dropping a v1 event" do
    assert "task_cancel" in Protocol.client_events()

    for type <- ~w(call_ready caption task) do
      assert type in Protocol.server_events()
    end

    # Every v1 event still has to be speakable: a v1 companion runs the Realtime
    # engine against this same daemon.
    for type <- ~w(client_hello call_start audio_chunk interrupt mute call_stop) do
      assert type in Protocol.client_events()
    end

    for type <-
          ~w(server_hello state audio_delta transcript_delta assistant_text_delta tool_event
             usage error playback_stop) do
      assert type in Protocol.server_events()
    end
  end

  # The floor stays at 1 while the ceiling rises: a v1 companion still runs the
  # Realtime engine, and an N/N-1 window would have dropped it at v3.
  test "negotiate serves every version from 1 to 7" do
    for version <- 1..7, do: assert(:ok = Protocol.negotiate(version))
    assert {:error, :client_too_new} = Protocol.negotiate(8)
  end

  # v7, window control in a call (M119): a hello that says the app has the
  # window picker, and `window_list` and `window_control` both ways.
  test "v7 adds window_list and window_control both ways without dropping an earlier event" do
    for type <- ~w(window_list window_control) do
      assert type in Protocol.client_events()
      assert type in Protocol.server_events()
    end

    for type <- ~w(client_hello call_start audio_chunk interrupt mute call_stop task_cancel
                   playback_progress camera screen frame) do
      assert type in Protocol.client_events()
    end
  end

  test "a client_hello says whether its app has the window picker, none when it is silent" do
    config = Config.normalize([])
    hello = &Protocol.decode_client_event(&1, config)

    assert {:ok, %{payload: %{"protocol_version" => 7, "window_control" => true}}} =
             hello.(~s({"type":"client_hello","protocol_version":7,"window_control":true}))

    assert {:ok, %{payload: %{"protocol_version" => 7, "window_control" => false}}} =
             hello.(~s({"type":"client_hello","protocol_version":7}))

    assert {:ok, %{payload: %{"protocol_version" => 6, "window_control" => false}}} =
             hello.(~s({"type":"client_hello","protocol_version":6,"screen":true}))

    assert {:error, :invalid_window_control} =
             hello.(~s({"type":"client_hello","protocol_version":7,"window_control":"yes"}))
  end

  test "decodes a window_list ask, which has no fields" do
    assert {:ok, %{type: "window_list", payload: %{}}} =
             Protocol.decode_client_event(~s({"type":"window_list"}), Config.normalize([]))
  end

  test "decodes window_control on with the list's id, and off with nothing else" do
    config = Config.normalize([])
    decode = &Protocol.decode_client_event(&1, config)

    assert {:ok, %{type: "window_control", payload: %{"on" => true, "window_id" => "3-2"}}} =
             decode.(~s({"type":"window_control","on":true,"window_id":"3-2"}))

    assert {:ok, %{type: "window_control", payload: payload}} =
             decode.(~s({"type":"window_control","on":false}))

    assert payload == %{"on" => false}

    too_long = String.duplicate("w", Protocol.window_id_max_bytes() + 1)

    for line <- [
          ~s({"type":"window_control"}),
          ~s({"type":"window_control","on":"true","window_id":"3-2"}),
          ~s({"type":"window_control","on":true}),
          ~s({"type":"window_control","on":true,"window_id":""}),
          ~s({"type":"window_control","on":true,"window_id":7}),
          ~s({"type":"window_control","on":true,"window_id":"#{too_long}"})
        ] do
      assert {:error, :invalid_window_control} = decode.(line), line
    end
  end

  # v6, the Mac's camera and screen (M117): a hello that says whether the
  # endpoint has a screen to share, the `screen` object that turns it on and
  # off as `camera` does, and `frame`, one still on this wire.
  test "v6 adds screen and frame without dropping an earlier event" do
    for type <- ~w(screen frame), do: assert(type in Protocol.client_events())

    for type <- ~w(client_hello call_start audio_chunk interrupt mute call_stop task_cancel
                   playback_progress camera) do
      assert type in Protocol.client_events()
    end
  end

  test "a client_hello says whether its endpoint has a screen, none when it is silent" do
    config = Config.normalize([])
    hello = &Protocol.decode_client_event(&1, config)

    assert {:ok, %{payload: %{"protocol_version" => 6, "camera" => true, "screen" => true}}} =
             hello.(~s({"type":"client_hello","protocol_version":6,"camera":true,"screen":true}))

    assert {:ok, %{payload: %{"protocol_version" => 5, "screen" => false}}} =
             hello.(~s({"type":"client_hello","protocol_version":5}))

    assert {:error, :invalid_screen} =
             hello.(~s({"type":"client_hello","protocol_version":6,"screen":1}))
  end

  test "decodes screen with the state it wants, and refuses one without it" do
    config = Config.normalize([])

    for on <- [true, false] do
      assert {:ok, %{type: "screen", payload: %{"on" => ^on}}} =
               Protocol.decode_client_event(~s({"type":"screen","on":#{on}}), config)
    end

    for line <- [~s({"type":"screen"}), ~s({"type":"screen","on":"false"})] do
      assert {:error, :invalid_screen} = Protocol.decode_client_event(line, config)
    end
  end

  describe "a frame" do
    # A JPEG opens with its start-of-image marker and the next marker's first byte.
    @jpeg <<0xFF, 0xD8, 0xFF, 0xE0, "still">>

    test "decodes one JPEG still with its source and size" do
      for source <- ~w(camera screen) do
        line = frame_line(%{"source" => source, "captured_ms" => 1_700_000})

        assert {:ok, %{type: "frame", payload: payload}} =
                 Protocol.decode_client_event(line, Config.normalize([]))

        assert payload == %{
                 "source" => String.to_existing_atom(source),
                 "jpeg" => @jpeg,
                 "width" => 768,
                 "height" => 432,
                 "captured_ms" => 1_700_000
               }
      end
    end

    test "takes no captured_ms, which is for logs" do
      assert {:ok, %{payload: %{"captured_ms" => nil}}} =
               Protocol.decode_client_event(frame_line(%{}), Config.normalize([]))
    end

    # The bounds the phone's `call_frame` has (`priv/mobile/PROTOCOL.md`).
    test "refuses a field outside its bound" do
      config = Config.normalize([])

      malformed = [
        %{"source" => "phone_screen"},
        %{"source" => nil},
        %{"jpeg" => "not base64!"},
        %{"jpeg" => ""},
        %{"jpeg" => Base.encode64("GIF89a")},
        %{"width" => 0},
        %{"height" => 4_097},
        %{"width" => "768"},
        %{"captured_ms" => -1}
      ]

      for fields <- malformed do
        assert {:error, :invalid_frame} =
                 Protocol.decode_client_event(frame_line(fields), config),
               "took #{inspect(fields)}"
      end

      assert {:error, :invalid_frame} =
               Protocol.decode_client_event(~s({"type":"frame","source":"camera"}), config)
    end

    test "takes a JPEG of up to 60 KiB and refuses a larger one" do
      config = Config.normalize([])
      max = Protocol.frame_max_jpeg_bytes()
      largest = @jpeg <> :binary.copy(<<0>>, max - byte_size(@jpeg))

      assert max == 60 * 1_024

      assert {:ok, %{payload: %{"jpeg" => ^largest}}} =
               Protocol.decode_client_event(
                 frame_line(%{"jpeg" => Base.encode64(largest)}),
                 config
               )

      too_large = Base.encode64(largest <> <<0>>)

      assert {:error, :frame_too_large} =
               Protocol.decode_client_event(frame_line(%{"jpeg" => too_large}), config)
    end

    defp frame_line(fields) do
      %{
        "type" => "frame",
        "source" => "camera",
        "jpeg" => Base.encode64(@jpeg),
        "width" => 768,
        "height" => 432
      }
      |> Map.merge(fields)
      |> Jason.encode!()
    end
  end

  # v5, the call that ends itself (M96): one server event, a normal end the
  # daemon starts, and nothing a client sends.
  test "v5 adds call_ended without dropping an earlier event" do
    assert "call_ended" in Protocol.server_events()
    assert {:ok, line} = Protocol.encode_server_event("call_ended", %{reason: "goodbye"})
    assert Jason.decode!(line) == %{"type" => "call_ended", "reason" => "goodbye"}
    refute "call_ended" in Protocol.client_events()

    for type <- ~w(call_ready caption task playback_stop) do
      assert type in Protocol.server_events()
    end
  end

  # v4, the phone's camera (M87 Phase 2): one client object, and a hello that
  # says whether the endpoint has a camera at all. An older peer's hello says
  # nothing of it, which is no camera.
  test "v4 adds camera without dropping an earlier event" do
    assert "camera" in Protocol.client_events()

    for type <- ~w(client_hello call_start audio_chunk interrupt mute call_stop task_cancel
                   playback_progress) do
      assert type in Protocol.client_events()
    end
  end

  test "a client_hello says whether its endpoint has a camera, none when it is silent" do
    config = Config.normalize([])
    hello = &Protocol.decode_client_event(&1, config)

    assert {:ok, %{payload: %{"protocol_version" => 4, "camera" => true}}} =
             hello.(~s({"type":"client_hello","protocol_version":4,"camera":true}))

    assert {:ok, %{payload: %{"protocol_version" => 4, "camera" => false}}} =
             hello.(~s({"type":"client_hello","protocol_version":4,"camera":false}))

    assert {:ok, %{payload: %{"protocol_version" => 3, "camera" => false}}} =
             hello.(~s({"type":"client_hello","protocol_version":3}))

    assert {:error, :invalid_camera} =
             hello.(~s({"type":"client_hello","protocol_version":4,"camera":"yes"}))
  end

  test "decodes camera with the state it wants, and refuses one without it" do
    config = Config.normalize([])

    assert {:ok, %{type: "camera", payload: %{"on" => true}}} =
             Protocol.decode_client_event(~s({"type":"camera","on":true}), config)

    assert {:ok, %{type: "camera", payload: %{"on" => false}}} =
             Protocol.decode_client_event(~s({"type":"camera","on":false}), config)

    for line <- [~s({"type":"camera"}), ~s({"type":"camera","on":"true"})] do
      assert {:error, :invalid_camera} = Protocol.decode_client_event(line, config)
    end
  end

  test "v3 adds playback_progress without dropping a v1 or v2 event" do
    assert "playback_progress" in Protocol.client_events()

    for type <- ~w(client_hello call_start audio_chunk interrupt mute call_stop task_cancel) do
      assert type in Protocol.client_events()
    end
  end

  test "decodes playback_progress with an id, the played milliseconds and the drain flag" do
    config = Config.normalize([])

    assert {:ok,
            %{
              type: "playback_progress",
              payload: %{"playback_id" => "p17", "played_ms" => 420, "drained" => false}
            }} =
             Protocol.decode_client_event(
               ~s({"type":"playback_progress","playback_id":"p17","played_ms":420,"drained":false}),
               config
             )

    assert {:ok, %{payload: %{"played_ms" => 0, "drained" => true}}} =
             Protocol.decode_client_event(
               ~s({"type":"playback_progress","playback_id":"p17","played_ms":0,"drained":true}),
               config
             )
  end

  test "a playback_id is a non-empty string of at most 64 bytes" do
    config = Config.normalize([])
    longest = String.duplicate("p", 64)

    assert {:ok, %{payload: %{"playback_id" => ^longest}}} =
             Protocol.decode_client_event(progress(~s("#{longest}"), "1", "false"), config)

    for id <- [nil, ~s(""), "7", "null", ~s("#{String.duplicate("p", 65)}")] do
      assert {:error, :missing_playback_id} =
               Protocol.decode_client_event(progress(id, "1", "false"), config),
             "expected playback_id #{inspect(id)} to be refused"
    end
  end

  test "rejects a playback_progress whose played_ms is not a non-negative integer" do
    config = Config.normalize([])

    for played_ms <- [nil, "-1", ~s("420"), "1.5", "null"] do
      assert {:error, :invalid_played_ms} =
               Protocol.decode_client_event(progress(~s("p1"), played_ms, "true"), config),
             "expected played_ms #{inspect(played_ms)} to be refused"
    end
  end

  # Required, not defaulted: a pet that leaves it out has not said whether the
  # id drained, and the daemon paces audio on exactly that.
  test "rejects a playback_progress without a boolean drained flag" do
    config = Config.normalize([])

    for drained <- [nil, ~s("true"), "1", "null"] do
      assert {:error, :invalid_drained} =
               Protocol.decode_client_event(progress(~s("p1"), "10", drained), config),
             "expected drained #{inspect(drained)} to be refused"
    end
  end

  test "decodes task_cancel with a non-empty delegation_id" do
    config = Config.normalize([])

    assert {:ok, %{type: "task_cancel", payload: %{"delegation_id" => "dg_1"}}} =
             Protocol.decode_client_event(
               ~s({"type":"task_cancel","delegation_id":"dg_1"}),
               config
             )
  end

  test "rejects a task_cancel without a usable delegation_id" do
    config = Config.normalize([])

    for frame <- [
          ~s({"type":"task_cancel"}),
          ~s({"type":"task_cancel","delegation_id":""}),
          ~s({"type":"task_cancel","delegation_id":7}),
          ~s({"type":"task_cancel","delegation_id":null})
        ] do
      assert {:error, :missing_delegation_id} = Protocol.decode_client_event(frame, config),
             "expected #{frame} to be refused"
    end
  end

  test "encodes the Live server frames" do
    assert {:ok, line} =
             Protocol.encode_server_event("call_ready", %{
               engine: "openai_live",
               call_id: "voice_live:1",
               provider_session_id: "sess_1",
               expires_at: 1_800,
               captions: true
             })

    assert %{"type" => "call_ready", "engine" => "openai_live", "captions" => true} =
             Jason.decode!(String.trim_trailing(line))

    assert {:ok, line} =
             Protocol.encode_server_event("caption", %{
               speaker: "user",
               delta: "hello ",
               start_ms: 0,
               end_ms: 400
             })

    assert %{"type" => "caption", "speaker" => "user", "delta" => "hello "} =
             Jason.decode!(String.trim_trailing(line))

    assert {:ok, line} =
             Protocol.encode_server_event("task", %{
               delegation_id: "dg_1",
               revision: 1,
               status: "running"
             })

    assert %{"type" => "task", "delegation_id" => "dg_1", "revision" => 1} =
             Jason.decode!(String.trim_trailing(line))
  end

  test "encodes the server_hello handshake reply" do
    assert {:ok, line} =
             Protocol.encode_server_event("server_hello", %{min_version: 1, max_version: 2})

    assert Jason.decode!(String.trim_trailing(line)) == %{
             "type" => "server_hello",
             "min_version" => 1,
             "max_version" => 2
           }
  end

  test "rejects removed half-duplex events" do
    config = Config.normalize([])

    assert {:error, {:unknown_event, "listen_start"}} =
             Protocol.decode_client_event(~s({"type":"listen_start"}), config)

    assert {:error, {:unknown_event, "listen_stop"}} =
             Protocol.decode_client_event(~s({"type":"listen_stop"}), config)

    assert {:error, {:unknown_event, "session_stop"}} =
             Protocol.decode_client_event(~s({"type":"session_stop"}), config)
  end

  test "rejects negative or non-integer audio_end_ms on interrupt" do
    config = Config.normalize([])

    assert {:error, :invalid_audio_end_ms} =
             Protocol.decode_client_event(~s({"type":"interrupt","audio_end_ms":-1}), config)

    assert {:error, :invalid_audio_end_ms} =
             Protocol.decode_client_event(~s({"type":"interrupt","audio_end_ms":"500"}), config)
  end

  test "decodes audio chunks from base64 and enforces configured decoded size" do
    config = Config.normalize(max_chunk_bytes: 4)
    encoded = Base.encode64("1234")

    assert {:ok, %{type: "audio_chunk", payload: %{"audio" => "1234"}}} =
             Protocol.decode_client_event(~s({"type":"audio_chunk","audio":"#{encoded}"}), config)

    too_large = Base.encode64("12345")

    assert {:error, {:chunk_too_large, 5, 4}} =
             Protocol.decode_client_event(
               ~s({"type":"audio_chunk","audio":"#{too_large}"}),
               config
             )
  end

  test "rejects malformed and unknown client events loudly" do
    config = Config.normalize([])

    assert {:error, :invalid_json} = Protocol.decode_client_event("{", config)

    assert {:error, {:unknown_event, "bogus"}} =
             Protocol.decode_client_event(~s({"type":"bogus"}), config)

    assert {:error, :missing_type} = Protocol.decode_client_event(~s({"audio":"x"}), config)
  end

  test "encodes daemon events as newline-delimited JSON" do
    assert {:ok, line} = Protocol.encode_server_event("state", %{state: "listening"})
    assert String.ends_with?(line, "\n")
    assert {:ok, decoded} = Jason.decode(String.trim_trailing(line))
    assert decoded == %{"type" => "state", "state" => "listening"}

    assert {:ok, line} = Protocol.encode_server_event("playback_stop", %{})
    assert Jason.decode!(String.trim_trailing(line)) == %{"type" => "playback_stop"}
  end

  # One `playback_progress` frame, each field spelled as raw JSON; `nil` leaves
  # the field out.
  defp progress(playback_id, played_ms, drained) do
    [{"playback_id", playback_id}, {"played_ms", played_ms}, {"drained", drained}]
    |> Enum.reject(fn {_key, raw} -> is_nil(raw) end)
    |> Enum.map_join(fn {key, raw} -> ~s(,"#{key}":#{raw}) end)
    |> then(&~s({"type":"playback_progress"#{&1}}))
  end
end
