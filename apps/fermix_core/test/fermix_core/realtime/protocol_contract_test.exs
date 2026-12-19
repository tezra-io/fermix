defmodule FermixCore.Realtime.ProtocolContractTest do
  @moduledoc """
  Guards the canonical wire-contract export under `priv/realtime/` against the
  source of truth (`FermixCore.Realtime.Protocol`). A downstream consumer
  (`fermix-macos`) vendors the schema and fixtures pinned by checksum, so if
  these drift from the module the pet ships against a contract the daemon no
  longer speaks. This test is the daemon half of the cross-repo compatibility
  check described in `PROTOCOL.md`.
  """

  use ExUnit.Case, async: true

  alias FermixCore.Realtime.CallClient
  alias FermixCore.Realtime.Config
  alias FermixCore.Realtime.Endpoint
  alias FermixCore.Realtime.LiveFrames
  alias FermixCore.Realtime.Protocol

  @schema_path Application.app_dir(:fermix_core, "priv/realtime/protocol.schema.json")
  @client_fixtures Application.app_dir(:fermix_core, "priv/realtime/fixtures/client_events.jsonl")
  @server_fixtures Application.app_dir(:fermix_core, "priv/realtime/fixtures/server_events.jsonl")
  @uuid_v4 ~r/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/
  # The reasons a Grok call closes the connection on its playback feedback, or
  # ends on a bound of its own.
  @playback_reasons ~w(unknown_playback playback_regressed playback_beyond_sent playback_stalled
                       playback_overflow call_ids_exhausted)

  setup_all do
    %{schema: @schema_path |> File.read!() |> Jason.decode!()}
  end

  test "the schema's event enums match the protocol module", %{schema: schema} do
    assert MapSet.new(schema["$defs"]["clientEvent"]["properties"]["type"]["enum"]) ==
             MapSet.new(Protocol.client_events())

    assert MapSet.new(schema["$defs"]["serverEvent"]["properties"]["type"]["enum"]) ==
             MapSet.new(Protocol.server_events())
  end

  test "the schema's advertised version matches the protocol module", %{schema: schema} do
    {min, max} = Protocol.supported_version_range()

    assert schema["x-protocol-version"] == Protocol.protocol_version()
    assert schema["x-supported-version-range"] == %{"min" => min, "max" => max}
  end

  test "every per-event schema def is wired into a discriminator (no dangling defs)" do
    # A per-event def that nothing $refs enforces nothing — the schema would then
    # validate malformed frames the daemon rejects. Assert the `$defs` are actually
    # reachable from the clientEvent/serverEvent discriminators.
    raw = File.read!(@schema_path)
    schema = Jason.decode!(raw)

    per_event_defs = Map.keys(schema["$defs"]) -- ["clientEvent", "serverEvent"]

    for name <- per_event_defs do
      assert raw =~ "#/$defs/#{name}", "schema def #{name} is defined but never referenced"
    end
  end

  test "the constraint-bearing defs require the fields the daemon enforces", %{schema: schema} do
    defs = schema["$defs"]

    assert "protocol_version" in defs["client_hello"]["required"]
    assert "audio" in defs["audio_chunk"]["required"]
    assert "min_version" in defs["server_hello"]["required"]
    assert "max_version" in defs["server_hello"]["required"]
    assert "reason" in defs["error"]["required"]
  end

  test "the v2 defs require the fields the daemon enforces", %{schema: schema} do
    defs = schema["$defs"]

    assert "delegation_id" in defs["task_cancel"]["required"]
    assert "engine" in defs["call_ready"]["required"]
    assert "call_id" in defs["call_ready"]["required"]
    assert "captions" in defs["call_ready"]["required"]

    for field <- ~w(speaker delta start_ms end_ms) do
      assert field in defs["caption"]["required"]
    end

    for field <- ~w(delegation_id revision status) do
      assert field in defs["task"]["required"]
    end
  end

  # Additive and optional: an older companion ignores a field it does not know.
  # A Realtime call's frames never carry it.
  test "call_ready, task and usage publish the call UUID as an optional field", %{
    schema: schema
  } do
    for name <- ~w(call_ready task usage) do
      definition = schema["$defs"][name]

      assert %{"type" => "string", "format" => "uuid"} = definition["properties"]["call_uuid"],
             "#{name} does not publish call_uuid"

      refute "call_uuid" in definition["required"], "#{name} requires call_uuid"
    end
  end

  # M56 §6: whether a Live call's hand-offs join the chat. Additive and
  # optional, like the UUID: an older companion ignores it.
  test "call_ready publishes the call's conversation as an optional field", %{schema: schema} do
    definition = schema["$defs"]["call_ready"]

    assert %{"enum" => ["chat", "private"]} = definition["properties"]["conversation"]
    refute "conversation" in definition["required"]

    golden =
      @server_fixtures
      |> fixture_lines()
      |> Enum.map(&Jason.decode!/1)
      |> Enum.find(&(&1["type"] == "call_ready"))

    assert golden["conversation"] == "chat"
  end

  # M56 §6: the chat row a task's result was shown at. Additive and optional:
  # an older companion ignores it, and nothing shown leaves it absent.
  test "task publishes the chat row its result was shown at as an optional field", %{
    schema: schema
  } do
    definition = schema["$defs"]["task"]

    assert %{"type" => "integer", "minimum" => 1} = definition["properties"]["server_seq"]
    refute "server_seq" in definition["required"]

    shown =
      @server_fixtures
      |> fixture_lines()
      |> Enum.map(&Jason.decode!/1)
      |> Enum.find(&(&1["type"] == "task" and Map.has_key?(&1, "server_seq")))

    assert %{"status" => "completed", "server_seq" => seq} = shown
    assert is_integer(seq) and seq > 0
  end

  # M56 §4.6, §6: a call in the chat's tasks outlive it, and the session says
  # so on the frame that detaches one. Both additive and optional: an older
  # companion ignores them.
  test "call_ready says whether tasks outlive the call, and task that one was detached", %{
    schema: schema
  } do
    ready = schema["$defs"]["call_ready"]
    task = schema["$defs"]["task"]

    assert %{"type" => "boolean"} = ready["properties"]["tasks_outlive_call"]
    refute "tasks_outlive_call" in ready["required"]
    assert %{"type" => "boolean"} = task["properties"]["detached"]
    refute "detached" in task["required"]

    golden =
      @server_fixtures
      |> fixture_lines()
      |> Enum.map(&Jason.decode!/1)

    assert %{"tasks_outlive_call" => true} = Enum.find(golden, &(&1["type"] == "call_ready"))

    assert %{"status" => "running", "detached" => true} =
             Enum.find(golden, &(&1["type"] == "task" and Map.has_key?(&1, "detached")))
  end

  test "the one-call refusal is a published error reason with a golden row", %{schema: schema} do
    reason = Protocol.call_in_progress()

    assert reason == "call_in_progress"
    assert schema["$defs"]["error"]["properties"]["reason"]["description"] =~ reason

    golden =
      @server_fixtures
      |> fixture_lines()
      |> Enum.map(&Jason.decode!/1)

    # The refusal names the endpoint holding the call, in the form the lease
    # and the daemon's `Endpoint` speak.
    assert %{"held_by" => held_by} =
             Enum.find(golden, &(&1["type"] == "error" and &1["reason"] == reason))

    assert {:ok, _endpoint} = Endpoint.parse(held_by)
    refute "held_by" in schema["$defs"]["error"]["required"]
    assert schema["$defs"]["error"]["properties"]["held_by"]["type"] == "string"
  end

  # M91 E3: while a paired accessory is the owner's voice device, the Mac's
  # own call_start is refused before any session, naming the device in the
  # Endpoint form and carrying the daemon's sentence, which the app renders.
  test "the voice device refusal is a published error reason with a golden row",
       %{schema: schema} do
    properties = schema["$defs"]["error"]["properties"]
    assert properties["reason"]["description"] =~ "voice_device_elsewhere"
    assert properties["voice_device"]["type"] == "string"
    assert properties["sentence"]["type"] == "string"

    golden =
      @server_fixtures
      |> fixture_lines()
      |> Enum.map(&Jason.decode!/1)
      |> Enum.find(&(&1["type"] == "error" and &1["reason"] == "voice_device_elsewhere"))

    assert %{"voice_device" => device, "sentence" => sentence} = golden
    assert {:ok, {:accessory, _id}} = Endpoint.parse(device)

    test = self()

    client =
      CallClient.new(
        endpoint: :desktop,
        protocol_version: 3,
        config: Config.current(),
        emit: fn frame ->
          send(test, {:emitted, frame})
          :ok
        end,
        task_supervisor: :unused_until_a_session_starts,
        voice_device: fn -> Endpoint.parse(device) end,
        accessories_enabled?: fn -> true end
      )

    assert {:stop, _client} = CallClient.call_start(client)
    assert_receive {:emitted, frame}
    assert Jason.decode!(Jason.encode!(frame)) == golden
    assert sentence != ""
  end

  # Fable review 3: a choice that cannot be read refuses the Mac's own call
  # with its own reason and sentence, and names no device.
  test "the unreadable voice device refusal is a published error reason with a golden row",
       %{schema: schema} do
    assert schema["$defs"]["error"]["properties"]["reason"]["description"] =~
             "voice_device_unreadable"

    golden =
      @server_fixtures
      |> fixture_lines()
      |> Enum.map(&Jason.decode!/1)
      |> Enum.find(&(&1["type"] == "error" and &1["reason"] == "voice_device_unreadable"))

    test = self()

    client =
      CallClient.new(
        endpoint: :desktop,
        protocol_version: 3,
        config: Config.current(),
        emit: fn frame ->
          send(test, {:emitted, frame})
          :ok
        end,
        task_supervisor: :unused_until_a_session_starts,
        voice_device: fn -> {:error, {:invalid_voice_device, "/invented"}} end
      )

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:stop, _client} = CallClient.call_start(client)
    end)

    assert_receive {:emitted, frame}
    assert Jason.decode!(Jason.encode!(frame)) == golden
    refute Map.has_key?(golden, "voice_device")
  end

  test "the golden Live frames carry the call UUID" do
    server_frames =
      @server_fixtures
      |> fixture_lines()
      |> Enum.map(&Jason.decode!/1)

    live_frames =
      Enum.filter(server_frames, fn frame ->
        frame["type"] in ~w(call_ready task) or
          (frame["type"] == "usage" and frame["status"] == "live")
      end)

    assert length(live_frames) == 7

    for frame <- live_frames do
      assert frame["call_uuid"] =~ @uuid_v4, "golden #{frame["type"]} has no call_uuid"
    end
  end

  test "the error def publishes the typed failure vocabulary", %{schema: schema} do
    error = schema["$defs"]["error"]["properties"]

    assert MapSet.new(error["kind"]["enum"]) ==
             MapSet.new(~w(update_required provider_refused cost_limit session_expired
                           close_timeout bridge_unavailable max_session_duration
                           provider_disconnected))

    assert error["detail"]["type"] == "string"
    assert error["required_for"]["enum"] == ["openai_live", "xai_realtime"]
  end

  test "call_ready publishes every engine the daemon runs", %{schema: schema} do
    assert MapSet.new(schema["$defs"]["call_ready"]["properties"]["engine"]["enum"]) ==
             MapSet.new(Config.valid_engines())
  end

  # v3, the Grok engine: the companion reports playback against the id the
  # daemon sent, so both ends of the id carry the same bound.
  test "the v3 defs require the fields the daemon enforces", %{schema: schema} do
    defs = schema["$defs"]
    config = Config.normalize([])

    for field <- ~w(playback_id played_ms drained) do
      assert field in defs["playback_progress"]["required"]
    end

    assert %{"type" => "integer", "minimum" => 0} =
             defs["playback_progress"]["properties"]["played_ms"]

    assert %{"type" => "boolean"} = defs["playback_progress"]["properties"]["drained"]

    refute "playback_id" in defs["audio_delta"]["required"]
    sent = defs["audio_delta"]["properties"]["playback_id"]
    echoed = defs["playback_progress"]["properties"]["playback_id"]
    assert %{"type" => "string", "minLength" => 1, "maxLength" => max} = sent
    assert Map.delete(echoed, "description") == Map.delete(sent, "description")

    longest = String.duplicate("p", max)
    assert %{playback_id: ^longest} = LiveFrames.audio_delta("AAAA", longest)
    assert_raise FunctionClauseError, fn -> LiveFrames.audio_delta("AAAA", longest <> "p") end

    frame = &~s({"type":"playback_progress","playback_id":"#{&1}","played_ms":0,"drained":true})
    assert {:ok, _event} = Protocol.decode_client_event(frame.(longest), config)

    assert {:error, :missing_playback_id} =
             Protocol.decode_client_event(frame.(longest <> "p"), config)
  end

  # v4, the phone's camera (M87 Phase 2): an optional flag on the hello, which
  # an older peer never sends, and one client object that states the camera's
  # state. Its refusals are published with golden rows: the one that closes a
  # connection sending it where it is not taken, and `camera_off`, which
  # refuses the event alone and leaves the call up.
  test "the v4 defs publish the camera as the daemon reads it", %{schema: schema} do
    defs = schema["$defs"]

    assert %{"type" => "boolean"} = defs["client_hello"]["properties"]["camera"]
    refute "camera" in defs["client_hello"]["required"]

    assert defs["camera"]["required"] == ["type", "on"]
    assert %{"type" => "boolean"} = defs["camera"]["properties"]["on"]

    description = defs["error"]["properties"]["reason"]["description"]

    golden =
      @server_fixtures
      |> fixture_lines()
      |> Enum.map(&Jason.decode!/1)

    for reason <- ~w(unsupported_by_endpoint camera_off) do
      assert description =~ reason, "the error def does not publish #{reason}"
      assert %{"type" => "error", "reason" => reason} in golden, "no golden #{reason} row"
    end

    assert description =~ "the two reasons that do not end the call"
    assert defs["camera"]["description"] =~ "the call goes on"

    clients =
      @client_fixtures
      |> fixture_lines()
      |> Enum.map(&Jason.decode!/1)

    assert %{"type" => "client_hello", "protocol_version" => 4, "camera" => true} in clients

    for on <- [true, false],
        do: assert(%{"type" => "camera", "on" => on} in clients, "no golden camera #{on}")
  end

  # v5, the call that ends itself (M96 §7): one server object with a required
  # reason, a golden row the daemon builds exactly, and a v5 hello.
  test "the v5 def publishes call_ended as the daemon builds it", %{schema: schema} do
    defs = schema["$defs"]

    assert defs["call_ended"]["required"] == ["type", "reason"]
    assert %{"type" => "string"} = defs["call_ended"]["properties"]["reason"]
    assert defs["call_ended"]["description"] =~ "no error"
    assert defs["call_ended"]["description"] =~ "connection stays open"

    golden =
      @server_fixtures
      |> fixture_lines()
      |> Enum.map(&Jason.decode!/1)
      |> Enum.find(&(&1["type"] == "call_ended"))

    assert golden == LiveFrames.call_ended(:goodbye) |> Jason.encode!() |> Jason.decode!()

    clients =
      @client_fixtures
      |> fixture_lines()
      |> Enum.map(&Jason.decode!/1)

    assert %{"type" => "client_hello", "protocol_version" => 5} in clients
  end

  # v6, the Mac's camera and screen (M117 Stage 2): an optional screen flag on
  # the hello, a screen object that states its state as camera does, and frame,
  # one JPEG still on this wire under the bounds the daemon reads it with. The
  # line cap PROTOCOL.md states is the one the socket reads with, and every
  # task-engine call_ready says who sees what the call shows.
  test "the v6 defs publish the Mac's camera and screen as the daemon reads them",
       %{schema: schema} do
    defs = schema["$defs"]

    assert %{"type" => "boolean"} = defs["client_hello"]["properties"]["screen"]
    refute "screen" in defs["client_hello"]["required"]

    assert defs["screen"]["required"] == ["type", "on"]
    assert %{"type" => "boolean"} = defs["screen"]["properties"]["on"]
    assert defs["screen"]["description"] =~ "the call goes on"

    frame = defs["frame"]
    assert frame["required"] == ["type", "source", "jpeg", "width", "height"]
    assert frame["properties"]["source"]["enum"] == ["camera", "screen"]
    base64_bound = 4 * div(Protocol.frame_max_jpeg_bytes() + 2, 3)
    assert %{"type" => "string", "maxLength" => ^base64_bound} = frame["properties"]["jpeg"]

    for side <- ~w(width height) do
      assert %{"type" => "integer", "minimum" => 1, "maximum" => 4_096} =
               frame["properties"][side]
    end

    assert %{"type" => "integer", "minimum" => 0} = frame["properties"]["captured_ms"]

    description = defs["error"]["properties"]["reason"]["description"]
    golden = @server_fixtures |> fixture_lines() |> Enum.map(&Jason.decode!/1)

    for reason <- ~w(screen_off frame_too_large) do
      assert description =~ reason, "the error def does not publish #{reason}"
      assert %{"type" => "error", "reason" => reason} in golden, "no golden #{reason} row"
    end

    assert %{"enum" => ["agent", "voice"]} = defs["call_ready"]["properties"]["seen_by"]
    refute "seen_by" in defs["call_ready"]["required"]

    for ready <- Enum.filter(golden, &(&1["type"] == "call_ready")),
        do: assert(ready["seen_by"] == "agent", "golden #{ready["engine"]} has no seen_by")

    clients = @client_fixtures |> fixture_lines() |> Enum.map(&Jason.decode!/1)

    assert %{
             "type" => "client_hello",
             "protocol_version" => 6,
             "camera" => true,
             "screen" => true
           } in clients

    for on <- [true, false],
        do: assert(%{"type" => "screen", "on" => on} in clients, "no golden screen #{on}")

    for source <- ~w(camera screen) do
      assert Enum.any?(clients, &(&1["type"] == "frame" and &1["source"] == source)),
             "no golden #{source} frame"
    end

    protocol_md = File.read!(Path.join(Path.dirname(@schema_path), "PROTOCOL.md"))
    assert protocol_md =~ delimited(Protocol.max_line_bytes())
  end

  test "the playback refusals are published error reasons with golden rows", %{schema: schema} do
    description = schema["$defs"]["error"]["properties"]["reason"]["description"]

    golden =
      @server_fixtures
      |> fixture_lines()
      |> Enum.map(&Jason.decode!/1)

    for reason <- @playback_reasons do
      assert description =~ reason, "the error def does not publish #{reason}"
      assert %{"type" => "error", "reason" => reason} in golden, "no golden #{reason} row"
    end
  end

  test "the golden Grok audio frame is the one the daemon builds" do
    golden =
      @server_fixtures
      |> fixture_lines()
      |> Enum.map(&Jason.decode!/1)
      |> Enum.find(&(&1["type"] == "audio_delta" and Map.has_key?(&1, "playback_id")))

    built =
      LiveFrames.audio_delta(golden["audio"], golden["playback_id"])
      |> Jason.encode!()
      |> Jason.decode!()

    assert built == golden
  end

  test "the golden fixtures carry every handshake version and every v2 and v3 frame" do
    client_types =
      @client_fixtures
      |> fixture_lines()
      |> Enum.map(&Jason.decode!/1)

    {min, max} = Protocol.supported_version_range()

    for version <- min..max do
      assert Enum.any?(
               client_types,
               &(&1["type"] == "client_hello" and &1["protocol_version"] == version)
             ),
             "no golden client_hello at version #{version}"
    end

    assert Enum.any?(client_types, &(&1["type"] == "task_cancel"))
    assert Enum.any?(client_types, &(&1["type"] == "playback_progress" and &1["drained"]))
    assert Enum.any?(client_types, &(&1["type"] == "playback_progress" and not &1["drained"]))

    server_frames =
      @server_fixtures
      |> fixture_lines()
      |> Enum.map(&Jason.decode!/1)

    for type <- ~w(call_ready caption task) do
      assert Enum.any?(server_frames, &(&1["type"] == type)), "no golden #{type} frame"
    end

    assert Enum.any?(server_frames, &(&1["type"] == "usage" and &1["status"] == "live")),
           "no golden Live usage frame"

    for engine <- ~w(openai_live xai_realtime) do
      assert Enum.any?(
               server_frames,
               &(&1["kind"] == "update_required" and &1["required_for"] == engine)
             ),
             "no golden update_required refusal for #{engine}"

      assert Enum.any?(server_frames, &(&1["type"] == "call_ready" and &1["engine"] == engine)),
             "no golden call_ready for #{engine}"
    end

    assert Enum.any?(
             server_frames,
             &(&1["type"] == "usage" and is_integer(&1["voice_text_items"]))
           ),
           "no golden Grok usage frame"
  end

  test "the golden server_hello advertises the module's live window", %{schema: _schema} do
    {min, max} = Protocol.supported_version_range()

    hello =
      @server_fixtures
      |> fixture_lines()
      |> Enum.map(&Jason.decode!/1)
      |> Enum.find(&(&1["type"] == "server_hello"))

    assert hello == %{"type" => "server_hello", "min_version" => min, "max_version" => max}
  end

  test "every golden client frame decodes against the live protocol" do
    config = Config.normalize([])

    for frame <- fixture_lines(@client_fixtures) do
      decoded = Jason.decode!(frame)
      assert decoded["type"] in Protocol.client_events(), "unknown client type in #{frame}"

      assert {:ok, %{type: _type}} = Protocol.decode_client_event(frame, config),
             "golden client frame did not decode: #{frame}"
    end
  end

  test "every golden server frame is reproduced exactly by the encoder" do
    for frame <- fixture_lines(@server_fixtures) do
      decoded = Jason.decode!(frame)
      type = decoded["type"]
      assert type in Protocol.server_events(), "unknown server type in #{frame}"

      assert {:ok, line} = Protocol.encode_server_event(type, Map.delete(decoded, "type"))

      assert Jason.decode!(String.trim_trailing(line)) == decoded,
             "encoder did not round-trip golden server frame: #{frame}"
    end
  end

  # 164864 as PROTOCOL.md writes it: 164,864.
  defp delimited(number) do
    number
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  defp fixture_lines(path) do
    path
    |> File.read!()
    |> String.split("\n", trim: true)
  end
end
