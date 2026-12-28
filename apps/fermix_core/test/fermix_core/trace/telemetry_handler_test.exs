defmodule FermixCore.Trace.TelemetryHandlerTest do
  use ExUnit.Case, async: false

  alias FermixCore.Agents.LifecycleTelemetry
  alias FermixCore.Attachments.Telemetry, as: AttachmentTelemetry
  alias FermixCore.Capabilities.MCP.Telemetry, as: MCPClientTelemetry
  alias FermixCore.Coding.Telemetry, as: CodingTelemetry
  alias FermixCore.ComputerUse.Telemetry, as: ComputerUseTelemetry
  alias FermixCore.Plugins.Auth.Telemetry, as: PluginAuthTelemetry
  alias FermixCore.Realtime.GistTelemetry
  alias FermixCore.Realtime.LiveTelemetry
  alias FermixCore.Tools.Telemetry, as: ToolTelemetry
  alias FermixCore.Trace
  alias FermixCore.Trace.TelemetryHandler
  alias FermixCore.Trips.Telemetry, as: TripTelemetry

  # The day Trace files under, handed in so a run across UTC midnight writes
  # and reads the same folder.
  @today ~D[2026-10-30]

  setup do
    tmp_dir = Path.join(System.tmp_dir!(), "fermix_tel_#{System.unique_integer([:positive])}")
    name = :"tel_trace_#{System.unique_integer([:positive])}"
    start_supervised!({Trace, base_dir: tmp_dir, name: name, today: fn -> @today end})

    prefix = "test-#{System.unique_integer([:positive])}"
    TelemetryHandler.attach(trace_server: name, handler_prefix: prefix)

    # `task_summary` is prompt content and obeys `capture_content`, so every
    # test here establishes the switch it needs rather than reading whatever an
    # earlier module left in the global app env.
    prior_telemetry = Application.get_env(:fermix_core, :telemetry, [])
    capture_content(true)

    on_exit(fn ->
      TelemetryHandler.detach(prefix)
      Application.put_env(:fermix_core, :telemetry, prior_telemetry)
      FermixTestSupport.SafeRm.rm_rf!(tmp_dir)
    end)

    %{dir: tmp_dir, server: name}
  end

  defp capture_content(enabled?) do
    prior = Application.get_env(:fermix_core, :telemetry, [])
    Application.put_env(:fermix_core, :telemetry, Keyword.put(prior, :capture_content, enabled?))
  end

  defp sync(server), do: :sys.get_state(server)

  defp read_entries(base_dir, type) do
    Path.join([base_dir, Date.to_iso8601(@today), "#{type}.jsonl"])
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  defp entries_for_session(entries, session_id) do
    Enum.filter(entries, &(&1["session_id"] == session_id))
  end

  defp find_entry!(entries, matcher) do
    Enum.find(entries, matcher) ||
      flunk("expected matching trace entry, got: #{inspect(entries, pretty: true)}")
  end

  defp assert_entries_in_order(entries, expected_entries) do
    indexes =
      Enum.map(expected_entries, fn entry ->
        Enum.find_index(entries, &(&1 == entry)) ||
          flunk("expected trace entry in ordered list, got: #{inspect(entry, pretty: true)}")
      end)

    assert indexes == Enum.sort(indexes)
    assert length(indexes) == length(Enum.uniq(indexes))
  end

  test "handle_event routes via the BAKED definition, not by re-looking up the event", %{
    dir: dir,
    server: server
  } do
    # Discriminating test: feed an event that the pre-change code would have
    # looked up to :llm_call ([:fermix, :provider, :call]) but bake the *tool*
    # definition (:tool_exec) into the config. The new handler routes by the
    # baked definition, so this MUST land as tool_exec with NO llm_call row.
    # Against the old event-lookup code it would land as llm_call and this
    # assertion fails — that is the regression guard.
    tool_def = %{event: [:fermix, :tool, :exec], trace_type: :tool_exec, agent_field: :agent}

    TelemetryHandler.handle_event(
      [:fermix, :provider, :call],
      %{duration_ms: 12},
      %{agent: "main", tool: "shell"},
      %{trace_server: server, definition: tool_def}
    )

    sync(server)

    llm_call_path = Path.join([dir, Date.to_iso8601(@today), "llm_call.jsonl"])
    refute File.exists?(llm_call_path)

    tool = find_entry!(read_entries(dir, :tool_exec), &(&1["tool"] == "shell"))
    assert tool["type"] == "tool_exec"
    assert tool["agent"] == "main"

    # And a custom trace_event in the baked definition is honored verbatim.
    failover_def = %{
      event: [:fermix, :provider, :failover],
      trace_type: :agent_event,
      agent_field: :agent,
      trace_event: "provider_failover"
    }

    TelemetryHandler.handle_event(
      failover_def.event,
      %{},
      %{agent: "main", from: "openai", to: "anthropic"},
      %{trace_server: server, definition: failover_def}
    )

    sync(server)

    failover = find_entry!(read_entries(dir, :agent_event), &(&1["event"] == "provider_failover"))
    assert failover["type"] == "agent_event"
    assert failover["to"] == "anthropic"
  end

  test "provider:call event creates llm_call trace", %{dir: dir, server: server} do
    :telemetry.execute(
      [:fermix, :provider, :call],
      %{duration_ms: 1500, tokens_in: 100, tokens_out: 50},
      %{agent: "main", provider: "openai", model: "gpt-4"}
    )

    sync(server)

    [entry] = read_entries(dir, :llm_call)
    assert entry["type"] == "llm_call"
    assert entry["agent"] == "main"
    assert entry["provider"] == "openai"
    assert entry["duration_ms"] == 1500
  end

  test "tool:exec event creates tool_exec trace", %{dir: dir, server: server} do
    :telemetry.execute(
      [:fermix, :tool, :exec],
      %{duration_ms: 120},
      %{agent: "main", tool: "shell", success: true}
    )

    sync(server)

    entries = read_entries(dir, :tool_exec)
    entry = Enum.find(entries, &(&1["agent"] == "main" and &1["tool"] == "shell"))
    assert entry["type"] == "tool_exec"
    assert entry["tool"] == "shell"
    assert entry["success"] == true
  end

  # Registry-completeness invariant (AGENTS.md "gate on the whole feature
  # surface"): the assertion is "NO phase this emitter can emit is missing from
  # the JSONL stream", written as a loop over `phases/0` so a phase added later
  # either joins the invariant or fails here.
  test "every outbound-MCP lifecycle phase reaches the JSONL trace stream", %{
    dir: dir,
    server: server
  } do
    phases = MCPClientTelemetry.phases()
    assert :telemetry.list_handlers(MCPClientTelemetry.lifecycle_event()) != []

    for phase <- phases do
      MCPClientTelemetry.emit_lifecycle(
        phase,
        %{source_id: {:plugin, "acme"}, plugin: "acme"},
        :ok,
        7
      )
    end

    sync(server)

    entries = read_entries(dir, :agent_event)
    lifecycle = Enum.filter(entries, &(&1["event"] == "mcp_client_lifecycle"))

    assert Enum.map(lifecycle, & &1["phase"]) == Enum.map(phases, &to_string/1)
    assert Enum.all?(lifecycle, &(&1["agent"] == "plugin:acme"))
    assert Enum.all?(lifecycle, &(&1["source_id"] == "plugin:acme"))
    assert Enum.all?(lifecycle, &(&1["duration_ms"] == 7))
  end

  test "mcp_client lifecycle rows carry the redacted error class", %{dir: dir, server: server} do
    MCPClientTelemetry.emit_lifecycle(
      :security_block,
      %{source_id: {:operator, "fs"}},
      {:error, {:tool_not_allowed, "acme_delete_note"}},
      3,
      session_id: "main-9",
      attempt: 2
    )

    sync(server)

    entry = find_entry!(read_entries(dir, :agent_event), &(&1["event"] == "mcp_client_lifecycle"))
    assert entry["agent"] == "operator:fs"
    assert entry["result"] == "error"
    assert entry["error_class"] == "tool_not_allowed"
    assert entry["session_id"] == "main-9"
    assert entry["attempt"] == 2
  end

  test "capability:mcp_name_collision event creates an agent_event trace", %{
    dir: dir,
    server: server
  } do
    MCPClientTelemetry.emit_collision(
      "fs-local",
      "read_file",
      "mcp_fs_local_read_file",
      {"fs.local", "read_file"}
    )

    sync(server)

    entry = find_entry!(read_entries(dir, :agent_event), &(&1["event"] == "mcp_name_collision"))
    assert entry["agent"] == "fs-local"
    assert entry["original"] == "read_file"
    assert entry["sanitized"] == "mcp_fs_local_read_file"
    assert entry["collided_with"] == %{"server" => "fs.local", "original" => "read_file"}
    assert entry["count"] == 1
  end

  test "plugin:dist event creates a plugin_dist agent_event trace", %{dir: dir, server: server} do
    :telemetry.execute(
      [:fermix, :plugin, :dist],
      %{duration_ms: 87},
      %{op: :install, plugin: "github", version: "1.2.0", result: :installed, reason: nil}
    )

    sync(server)

    entries = read_entries(dir, :agent_event)
    entry = find_entry!(entries, &(&1["event"] == "plugin_dist"))
    assert entry["agent"] == "install"
    assert entry["plugin"] == "github"
    assert entry["version"] == "1.2.0"
    assert entry["result"] == "installed"
    assert entry["duration_ms"] == 87
  end

  # A failed plugin sign-in was invisible: nothing handled the event. It is now a
  # plugin_auth row keyed on the plugin, carrying the class and, for a refused
  # sign-in client, the vendor's own words.
  test "plugin:auth event creates a plugin_auth agent_event trace", %{dir: dir, server: server} do
    refused = %{
      provider: "x",
      provider_name: "X",
      status: 401,
      error: "unauthorized_client",
      description: "Missing valid authorization header"
    }

    :ok =
      PluginAuthTelemetry.emit(
        :login,
        "x",
        {:error, {:oauth_client_rejected, refused}},
        PluginAuthTelemetry.start()
      )

    sync(server)

    entries = read_entries(dir, :agent_event)
    entry = find_entry!(entries, &(&1["event"] == "plugin_auth" and &1["plugin"] == "x"))
    assert entry["agent"] == "x"
    assert entry["plugin"] == "x"
    assert entry["op"] == "login"
    assert entry["result"] == "error"
    assert entry["error_class"] == "oauth_client_rejected"
    assert entry["vendor_error"] == "unauthorized_client"
    assert entry["vendor_description"] == "Missing valid authorization header"
    assert is_integer(entry["duration_ms"])
  end

  # Each point of one request has its ID, so what became of it is read as one story.
  test "what a terminal asks approval for is an agent_event trace of what came of it", %{
    dir: dir,
    server: server
  } do
    asked = %{request_id: "opaque", vendor: "claude", waited_ms: 0, state: :asked}
    held = %{asked | state: :held, waited_ms: 150}
    held = Map.merge(held, %{task_id: "session", decision_id: "card"})
    CodingTelemetry.terminal_request(asked)
    CodingTelemetry.terminal_request(held)
    CodingTelemetry.terminal_request(%{held | state: :answer_refused} |> Map.put(:reason, :stale))
    CodingTelemetry.terminal_request(%{held | state: :answer_unconfirmed, waited_ms: 8_000})
    ended = %{held | state: :ended, waited_ms: 9_000}
    CodingTelemetry.terminal_request(Map.merge(ended, %{outcome: :allowed, by: :app}))

    # What a fault carries stays out, as does all that is not the event's own.
    fault = {:file, "/an/invented/folder", :enoent}
    refused = %{outcome: :no_card, reason: fault, detail: "an invented command"}
    CodingTelemetry.terminal_request(Map.merge(%{asked | state: :ended}, refused))

    # An answer to a card that nobody holds, and a look at its rule: there is no request
    # to name.
    nobody = %{request_id: nil, vendor: nil, waited_ms: 0, state: :answer_refused}
    CodingTelemetry.terminal_request(Map.put(nobody, :reason, :inactive))
    looked = %{nobody | state: :preview_refused}
    CodingTelemetry.terminal_request(Map.put(looked, :reason, :already_resolved))
    sync(server)

    entries =
      for %{"event" => "code_terminal_request"} = entry <- read_entries(dir, :agent_event),
          do: Map.drop(entry, ["ts", "type", "event"])

    same = %{
      "agent" => "code",
      "vendor" => "claude",
      "request_id" => "opaque",
      "reason" => nil
    }

    card = %{"task_id" => "session", "decision_id" => "card"}

    assert entries == [
             Map.merge(same, %{"state" => "asked", "waited_ms" => 0}),
             same |> Map.merge(card) |> Map.merge(%{"state" => "held", "waited_ms" => 150}),
             same
             |> Map.merge(card)
             |> Map.merge(%{"state" => "answer_refused", "waited_ms" => 150, "reason" => "stale"}),
             same
             |> Map.merge(card)
             |> Map.merge(%{"state" => "answer_unconfirmed", "waited_ms" => 8_000}),
             same
             |> Map.merge(card)
             |> Map.merge(%{
               "state" => "ended",
               "waited_ms" => 9_000,
               "outcome" => "allowed",
               "by" => "app"
             }),
             Map.merge(same, %{
               "state" => "ended",
               "waited_ms" => 0,
               "outcome" => "no_card",
               "reason" => "file"
             }),
             %{
               "agent" => "code",
               "vendor" => nil,
               "request_id" => nil,
               "state" => "answer_refused",
               "waited_ms" => 0,
               "reason" => "inactive"
             },
             %{
               "agent" => "code",
               "vendor" => nil,
               "request_id" => nil,
               "state" => "preview_refused",
               "waited_ms" => 0,
               "reason" => "already_resolved"
             }
           ]
  end

  # The reason comes with a path, or with Claude Code's words: only its kind goes on.
  test "a terminal's requests turned on or off are an agent_event trace of kinds alone", %{
    dir: dir,
    server: server
  } do
    said = %{command: "claude plugin install", code: "blocked", words: "an invented sentence"}
    CodingTelemetry.terminal_switch(:turn_on, :off, {:command_failed, said})
    CodingTelemetry.terminal_switch(:turn_off, :cut_off, :timed_out)
    CodingTelemetry.terminal_switch(:turn_on, :refused, {:file, "/an/invented/folder", :enoent})
    sync(server)

    entries =
      for %{"event" => "code_terminal_switch"} = entry <- read_entries(dir, :agent_event),
          do: Map.drop(entry, ["ts", "type", "event"])

    assert entries == [
             %{
               "agent" => "code",
               "asked" => "turn_on",
               "outcome" => "off",
               "reason" => "command_failed",
               "count" => 1
             },
             %{
               "agent" => "code",
               "asked" => "turn_off",
               "outcome" => "cut_off",
               "reason" => "timed_out",
               "count" => 1
             },
             %{
               "agent" => "code",
               "asked" => "turn_on",
               "outcome" => "refused",
               "reason" => "file",
               "count" => 1
             }
           ]
  end

  test "timeout:expired event creates a timeout agent_event trace", %{dir: dir, server: server} do
    :telemetry.execute(
      [:fermix, :timeout, :expired],
      %{ms: 30_000},
      %{name: :cu_sidecar_action, session_id: "cua_1"}
    )

    sync(server)

    entries = read_entries(dir, :agent_event)
    entry = find_entry!(entries, &(&1["event"] == "timeout"))
    assert entry["agent"] == "cu_sidecar_action"
    assert entry["session_id"] == "cua_1"
    assert entry["ms"] == 30_000
  end

  test "agent_loop:context_compaction and :context_recovery events create agent_event traces",
       %{dir: dir, server: server} do
    :telemetry.execute(
      [:fermix, :agent_loop, :context_compaction],
      %{count: 1, results: 2, bytes_before: 24_000, bytes_after: 900},
      %{agent: "main", session_id: "s_1", iteration: 4, level: 1, trigger: :budget}
    )

    :telemetry.execute(
      [:fermix, :agent_loop, :context_recovery],
      %{count: 1},
      %{agent: "main", session_id: "s_1", iteration: 4, round: 1, outcome: :recovered}
    )

    sync(server)

    entries = read_entries(dir, :agent_event)
    compaction = find_entry!(entries, &(&1["event"] == "context_compaction"))
    assert compaction["agent"] == "main"
    assert compaction["session_id"] == "s_1"
    assert compaction["iteration"] == 4
    assert compaction["level"] == 1
    assert compaction["trigger"] == "budget"
    assert compaction["results"] == 2
    assert compaction["bytes_before"] == 24_000
    assert compaction["bytes_after"] == 900

    recovery = find_entry!(entries, &(&1["event"] == "context_recovery"))
    assert recovery["agent"] == "main"
    assert recovery["round"] == 1
    assert recovery["outcome"] == "recovered"
  end

  test "channel:message event creates channel_msg trace", %{dir: dir, server: server} do
    :telemetry.execute(
      [:fermix, :channel, :message],
      %{},
      %{direction: "inbound", channel: "telegram", sender: "user123"}
    )

    sync(server)

    [entry] = read_entries(dir, :channel_msg)
    assert entry["type"] == "channel_msg"
    assert entry["channel"] == "telegram"
    assert entry["direction"] == "inbound"
  end

  test "channel:reply event creates a reply_delivery agent_event trace", %{
    dir: dir,
    server: server
  } do
    :telemetry.execute(
      [:fermix, :channel, :reply],
      %{duration_us: 1200},
      %{channel: "telegram", reply_type: :text, status: :ok}
    )

    sync(server)

    entries = read_entries(dir, :agent_event)
    entry = find_entry!(entries, &(&1["event"] == "reply_delivery"))
    assert entry["agent"] == "telegram"
    assert entry["reply_type"] == "text"
    assert entry["status"] == "ok"
    assert entry["duration_us"] == 1200
  end

  test "channel:pair event creates a bounded channel_pair agent_event trace", %{
    dir: dir,
    server: server
  } do
    :telemetry.execute(
      [:fermix, :channel, :pair],
      %{count: 1, duration_us: 42},
      %{channel: :mobile, status: :approved}
    )

    sync(server)

    entries = read_entries(dir, :agent_event)
    entry = find_entry!(entries, &(&1["event"] == "channel_pair"))
    assert entry["agent"] == "mobile"
    assert entry["channel"] == "mobile"
    assert entry["status"] == "approved"
    assert entry["count"] == 1
    assert entry["duration_us"] == 42
    refute Map.has_key?(entry, "content")
  end

  test "channel:push event creates a bounded channel_push agent_event trace", %{
    dir: dir,
    server: server
  } do
    :telemetry.execute(
      [:fermix, :channel, :push],
      %{count: 1, duration_us: 73},
      %{channel: :mobile, status: :failed}
    )

    sync(server)

    entries = read_entries(dir, :agent_event)
    entry = find_entry!(entries, &(&1["event"] == "channel_push"))
    assert entry["agent"] == "mobile"
    assert entry["channel"] == "mobile"
    assert entry["status"] == "failed"
    assert entry["count"] == 1
    assert entry["duration_us"] == 73
    refute Map.has_key?(entry, "content")
  end

  test "channel:transport event creates a bounded channel_transport agent_event trace", %{
    dir: dir,
    server: server
  } do
    :telemetry.execute(
      [:fermix, :channel, :transport],
      %{count: 1, consecutive_failures: 312},
      %{channel: :telegram, status: :degraded, error_class: :timeout}
    )

    sync(server)

    entries = read_entries(dir, :agent_event)
    entry = find_entry!(entries, &(&1["event"] == "channel_transport"))
    assert entry["agent"] == "telegram"
    assert entry["channel"] == "telegram"
    assert entry["status"] == "degraded"
    assert entry["error_class"] == "timeout"
    assert entry["consecutive_failures"] == 312
    refute Map.has_key?(entry, "content")
  end

  # M91: the accessory link's three events, sessionless points and the call's
  # counters, each a row of its own; an event missing from
  # `event_definitions/0` would be invisible with no error.
  test "every accessory link event reaches the JSONL trace stream", %{dir: dir, server: server} do
    alias FermixCore.Accessories.Telemetry, as: AccessoryTelemetry

    id = String.duplicate("cd", 32)

    AccessoryTelemetry.emit_attach(:attached, 900, %{
      mode: :attach,
      phase: :proving,
      kind: "stackchan",
      accessory_id: id,
      accessory_refusal: nil
    })

    AccessoryTelemetry.emit_fault(:crc_mismatch, :receive, 1)

    AccessoryTelemetry.emit_call_link("voice_live:9", %{mic_frames: 50, duration_ms: 1_000}, %{
      endpoint: "accessory:" <> id,
      engine: "openai_live",
      source: :head_swipe,
      reason: :end_request
    })

    sync(server)

    rows =
      dir
      |> read_entries(:agent_event)
      |> Enum.filter(&String.starts_with?(&1["event"] || "", "accessory_"))

    assert Enum.map(rows, & &1["event"]) ==
             Enum.map(AccessoryTelemetry.trace_event_definitions(), & &1.trace_event)

    [attach, fault, call] = rows
    assert attach["agent"] == "attached" and attach["endpoint"] == "accessory:" <> id
    assert attach["phase"] == "proving"
    assert fault["agent"] == "crc_mismatch" and fault["stage"] == "receive"
    assert call["session_id"] == "voice_live:9" and call["mic_frames"] == 50
  end

  # M89: a trip's read and edit are agent events keyed on their component,
  # counts and Fermix's own words only.
  test "a trip read and a trip edit become trip_read and trip_edit agent_event rows", %{
    dir: dir,
    server: server
  } do
    context = %{session_id: "main-trips-1"}

    TripTelemetry.emit_read(
      context,
      %{scope: :days, trips: 1, outcome: :ok, made_via: "chat", error_code: nil},
      700
    )

    TripTelemetry.emit_edit(
      context,
      %{
        trips: 1,
        ops: 3,
        lookups: 2,
        placed: 1,
        offered: 1,
        not_found: 0,
        not_looked_up: 0,
        places_left: 1,
        outcome: :refused,
        made_via: "chat",
        error_code: "title_taken",
        backend: "apple_maps",
        rate_limited: false,
        stop_reason: :deadline,
        stop_code: nil,
        towns: 1,
        towns_found: 1,
        towns_not_found: 0,
        towns_stop_reason: nil
      },
      2_500
    )

    # M89 D13 B: the trip placer's run bookends route the same way.
    run = %{session_id: "trip_place:0123456789abcdef", trigger: :computer}
    :ok = TripTelemetry.emit_place_start(run, %{waiting: 2, expired: 0, unresolved_towns: 0})

    :ok =
      TripTelemetry.emit_place_complete(
        run,
        %{
          backend: "computer",
          skipped: nil,
          stop_reason: nil,
          stop_code: nil,
          placed: 2,
          waiting: 0,
          stopped_waiting: 0,
          expired: 0,
          superseded: 0,
          lookups: 2,
          trips: 1,
          failed: 0,
          towns: 0,
          towns_found: 0,
          towns_not_found: 0,
          towns_stop_reason: nil
        },
        9_000
      )

    :ok = TripTelemetry.emit_place_error(run, "crashed", "RuntimeError", 40)

    sync(server)

    rows =
      dir
      |> read_entries(:agent_event)
      |> Enum.filter(&String.starts_with?(&1["event"] || "", "trip_"))

    assert Enum.map(rows, & &1["event"]) ==
             Enum.map(TripTelemetry.trace_event_definitions(), & &1.trace_event)

    [read, edit, started, completed, failed] = rows
    assert read["agent"] == "trips" and read["scope"] == "days" and read["trips"] == 1
    assert read["session_id"] == "main-trips-1"
    assert edit["ops"] == 3 and edit["placed"] == 1 and edit["backend"] == "apple_maps"
    assert edit["places_left"] == 1
    assert edit["outcome"] == "refused" and edit["error_code"] == "title_taken"
    assert edit["stop_reason"] == "deadline" and Map.has_key?(edit, "stop_code")

    for row <- [started, completed, failed] do
      assert row["agent"] == "trips" and row["session_id"] == "trip_place:0123456789abcdef"
      assert row["trigger"] == "computer"
    end

    assert started["waiting"] == 2
    assert completed["placed"] == 2 and completed["backend"] == "computer"
    assert failed["error_code"] == "crashed" and failed["reason"] == "RuntimeError"
  end

  test "an attachment ingest becomes an attachment_ingest agent_event row, never its bytes", %{
    dir: dir,
    server: server
  } do
    still = %FermixCore.Attachments{
      kind: :still,
      mime_type: "image/png",
      name: "chart.png",
      size_bytes: 9,
      bytes: "PNG-BYTES"
    }

    capture_content(false)
    :ok = AttachmentTelemetry.emit_ingest("telegram", still, 1_200)
    capture_content(true)
    :ok = AttachmentTelemetry.emit_ingest("telegram", still, 1_300)
    sync(server)

    [quiet, named] =
      dir |> read_entries(:agent_event) |> Enum.filter(&(&1["event"] == "attachment_ingest"))

    assert quiet["agent"] == "still"
    assert quiet["channel"] == "telegram"
    assert quiet["outcome"] == "image"
    assert quiet["mime"] == "image/png"
    assert quiet["bytes"] == 9
    assert quiet["rendered_bytes"] == 9
    assert quiet["parts"] == 1
    assert quiet["duration_us"] == 1_200
    refute Map.has_key?(quiet, "name")
    assert named["name"] == "chart.png"

    refute File.read!(Path.join([dir, Date.to_iso8601(@today), "agent_event.jsonl"])) =~
             "PNG-BYTES"
  end

  test "a video's frames and the fate of its sound reach the ingest row, never the words", %{
    dir: dir,
    server: server
  } do
    clip = %FermixCore.Attachments{
      kind: :video,
      mime_type: "video/mp4",
      size_bytes: 40,
      bytes: "MP4-BYTES",
      frames: [%{mime_type: "image/jpeg", bytes: "F1"}, %{mime_type: "image/jpeg", bytes: "F22"}],
      sound: {:transcript, "SECRET-WORDS"}
    }

    deaf = %{clip | frames: [], status: {:unusable, {:render_failed, {:ffmpeg_exit, 1, "bad"}}}}
    deaf = %{deaf | sound: {:failed, :not_configured}}
    mute = %{clip | sound: :no_sound}

    capture_content(false)
    :ok = AttachmentTelemetry.emit_ingest("slack", clip, 9_000)
    :ok = AttachmentTelemetry.emit_ingest("slack", deaf, 9_100)
    :ok = AttachmentTelemetry.emit_ingest("slack", mute, 9_200)
    sync(server)

    [read, failed, silent] =
      dir |> read_entries(:agent_event) |> Enum.filter(&(&1["event"] == "attachment_ingest"))

    assert silent["sound"] == "no_sound"

    assert read["outcome"] == "frames"
    assert read["parts"] == 2
    assert read["rendered_bytes"] == 5
    assert read["sound"] == "transcript"
    assert read["sound_detail"] == nil

    assert failed["outcome"] == "unusable"
    assert failed["reason"] == "render_failed"
    assert failed["detail"] =~ "ffmpeg_exit"
    assert failed["sound"] == "failed"
    assert failed["sound_detail"] == ":not_configured"

    refute File.read!(Path.join([dir, Date.to_iso8601(@today), "agent_event.jsonl"])) =~
             "SECRET-WORDS"
  end

  test "a workspace save becomes an attachment_save agent_event row", %{
    dir: dir,
    server: server
  } do
    stats = %{
      saved: 2,
      failed: 1,
      files: 3,
      bytes: 120,
      pruned_files: 4,
      pruned_bytes: 900,
      first_failure: "could not write media file: no space left on device"
    }

    :ok = AttachmentTelemetry.emit_save("telegram", "main-77", stats, 3_400)
    sync(server)

    [row] = dir |> read_entries(:agent_event) |> Enum.filter(&(&1["event"] == "attachment_save"))

    assert row["agent"] == "telegram"
    assert row["session_id"] == "main-77"
    assert row["outcome"] == "failed"
    assert row["detail"] == "could not write media file: no space left on device"

    assert Map.take(row, ~w(saved failed files bytes pruned_files pruned_bytes duration_us)) ==
             %{
               "saved" => 2,
               "failed" => 1,
               "files" => 3,
               "bytes" => 120,
               "pruned_files" => 4,
               "pruned_bytes" => 900,
               "duration_us" => 3_400
             }
  end

  test "memory:review event creates a memory_review agent_event trace", %{
    dir: dir,
    server: server
  } do
    :telemetry.execute(
      [:fermix, :memory, :review],
      %{duration_us: 1_500_000, ops_added: 1, ops_replaced: 0, ops_archived: 0, ops_skipped: 0},
      %{
        agent: "main",
        session_id: "memory_review:main:telegram:c1:root:42",
        conversation_key: "telegram:c1:root",
        channel: "telegram",
        chat_id: "c1",
        status: :ok,
        fired: true
      }
    )

    sync(server)

    entries = read_entries(dir, :agent_event)
    entry = find_entry!(entries, &(&1["event"] == "memory_review"))
    assert entry["agent"] == "main"
    assert entry["session_id"] == "memory_review:main:telegram:c1:root:42"
    assert entry["status"] == "ok"
    assert entry["ops_added"] == 1
  end

  test "telemetry data merges measurements and metadata", %{dir: dir, server: server} do
    :telemetry.execute(
      [:fermix, :provider, :call],
      %{duration_ms: 2000},
      %{agent: "skill_1", provider: "anthropic", model: "claude-4"}
    )

    sync(server)

    [entry] = read_entries(dir, :llm_call)
    assert entry["duration_ms"] == 2000
    assert entry["provider"] == "anthropic"
    assert entry["model"] == "claude-4"
  end

  test "defaults agent to unknown when missing", %{dir: dir, server: server} do
    :telemetry.execute(
      [:fermix, :tool, :exec],
      %{duration_ms: 50},
      %{tool: "http"}
    )

    sync(server)

    entries = read_entries(dir, :tool_exec)
    entry = Enum.find(entries, &(&1["tool"] == "http"))
    assert entry["agent"] == "unknown"
  end

  test "agent lifecycle events create agent_event traces with explicit event names", %{
    dir: dir,
    server: server
  } do
    LifecycleTelemetry.agent_start(
      "coding-skill",
      :skill,
      "skill-session-1",
      parent: "main",
      parent_session: "main-session-1"
    )

    LifecycleTelemetry.agent_task_start(
      "coding-skill",
      :skill,
      "skill-session-1",
      "Read README",
      parent: "main",
      parent_session: "main-session-1"
    )

    LifecycleTelemetry.agent_task_complete(
      "coding-skill",
      :skill,
      "skill-session-1",
      true,
      87,
      2,
      parent: "main",
      parent_session: "main-session-1"
    )

    LifecycleTelemetry.agent_stop(
      "coding-skill",
      :skill,
      "skill-session-1",
      :normal,
      87,
      parent: "main",
      parent_session: "main-session-1"
    )

    sync(server)

    session_entries =
      dir
      |> read_entries(:agent_event)
      |> entries_for_session("skill-session-1")

    start_entry = find_entry!(session_entries, &(&1["event"] == "agent_start"))

    task_start_entry =
      find_entry!(session_entries, fn entry ->
        entry["event"] == "agent_task_start" and entry["task_summary"] == "Read README"
      end)

    task_complete_entry = find_entry!(session_entries, &(&1["event"] == "agent_task_complete"))
    stop_entry = find_entry!(session_entries, &(&1["event"] == "agent_stop"))

    assert_entries_in_order(session_entries, [
      start_entry,
      task_start_entry,
      task_complete_entry,
      stop_entry
    ])

    assert Enum.map(session_entries, & &1["event"]) == [
             "agent_start",
             "agent_task_start",
             "agent_task_complete",
             "agent_stop"
           ]

    assert start_entry["event"] == "agent_start"
    assert start_entry["agent"] == "coding-skill"
    assert start_entry["name"] == "coding-skill"
    assert start_entry["role"] == "skill"
    assert start_entry["session_id"] == "skill-session-1"
    assert start_entry["parent"] == "main"
    assert start_entry["parent_session"] == "main-session-1"

    assert task_start_entry["event"] == "agent_task_start"
    assert task_start_entry["task_summary"] == "Read README"

    assert task_complete_entry["event"] == "agent_task_complete"
    assert task_complete_entry["duration_ms"] == 87
    assert task_complete_entry["iterations"] == 2
    assert task_complete_entry["success"] == true

    assert stop_entry["event"] == "agent_stop"
    assert stop_entry["duration_ms"] == 87
    assert stop_entry["reason"] == "normal"
  end

  # A task summary is the leading text of the delegated prompt — the owner's own
  # words. `capture_content: false` means "no prompt or response bodies in
  # traces", so the summary must not ride the lifecycle event either. The
  # posture is ESTABLISHED here rather than assumed — content capture is on by
  # default now, and a test that reads a global default instead of setting one
  # is the order-dependent flake this file has had before. The Opik exporter
  # renders this field as the trace's `input`, so leaking it here leaks it off
  # the machine.
  test "task summaries stay out of traces when content capture is off", %{
    dir: dir,
    server: server
  } do
    capture_content(false)

    LifecycleTelemetry.agent_task_start(
      "coding-skill",
      :skill,
      "private-session-1",
      "Book the clinic appointment for Dr Vance"
    )

    LifecycleTelemetry.skill_invoke(
      "coding",
      "private-session-2",
      "Book the clinic appointment for Dr Vance",
      true,
      12,
      "main-session-1"
    )

    sync(server)
    entries = read_entries(dir, :agent_event)

    for session <- ~w(private-session-1 private-session-2) do
      entry = find_entry!(entries, &(&1["session_id"] == session))
      refute Map.has_key?(entry, "task_summary")
      assert entry["session_id"] == session
    end

    refute File.read!(Path.join([dir, Date.to_iso8601(@today), "agent_event.jsonl"])) =~
             "Dr Vance"
  end

  test "skill lifecycle events create agent_event traces with skill correlation", %{
    dir: dir,
    server: server
  } do
    LifecycleTelemetry.skill_invoke(
      "coding-skill",
      "skill-session-2",
      "Fix failing test",
      true,
      41,
      "main-session-2",
      parent: "main"
    )

    LifecycleTelemetry.skill_journal_write(
      "coding-skill",
      "skill-session-2",
      "/tmp/fake-journal.md",
      512
    )

    sync(server)

    session_entries =
      dir
      |> read_entries(:agent_event)
      |> entries_for_session("skill-session-2")

    invoke_entry =
      find_entry!(session_entries, fn entry ->
        entry["event"] == "skill_invoke" and entry["task_summary"] == "Fix failing test"
      end)

    journal_entry =
      find_entry!(session_entries, fn entry ->
        entry["event"] == "skill_journal_write" and entry["path"] == "/tmp/fake-journal.md"
      end)

    assert_entries_in_order(session_entries, [invoke_entry, journal_entry])

    assert Enum.map(session_entries, & &1["event"]) == [
             "skill_invoke",
             "skill_journal_write"
           ]

    assert invoke_entry["event"] == "skill_invoke"
    assert invoke_entry["agent"] == "coding-skill"
    assert invoke_entry["skill"] == "coding-skill"
    assert invoke_entry["session_id"] == "skill-session-2"
    assert invoke_entry["task_summary"] == "Fix failing test"
    assert invoke_entry["success"] == true
    assert invoke_entry["duration_ms"] == 41
    assert invoke_entry["parent"] == "main"
    assert invoke_entry["parent_session"] == "main-session-2"

    assert journal_entry["event"] == "skill_journal_write"
    assert journal_entry["agent"] == "coding-skill"
    assert journal_entry["skill"] == "coding-skill"
    assert journal_entry["session_id"] == "skill-session-2"
    assert journal_entry["path"] == "/tmp/fake-journal.md"
    assert journal_entry["bytes"] == 512
  end

  # A Live voice call is a run kind whose phases are the ONLY record of what the
  # provider session did — there is no per-turn row for the call itself. A phase
  # missing from `event_definitions/0` is invisible in the JSONL with no error,
  # so the invariant is written over every event the emitter can produce rather
  # than over a hand-listed subset.
  test "every voice_live phase reaches the JSONL trace stream", %{dir: dir, server: server} do
    meta = %{
      session_id: "voice_live:1",
      engine: "openai_live",
      provider: "openai",
      parent_session: "main-4",
      device_id: "dev-1",
      model: "gpt-live-1",
      voice: "marin",
      provider_session_id: "sess_live_abc"
    }

    delegation = %{delegation_id: "dlg_1", revision: 1, turn_session_id: "voice_delegation_7"}

    LiveTelemetry.call_start(meta, 900_000, %{
      instructions_bytes: 2_861,
      input_items: 0,
      input_bytes: 0
    })

    LiveTelemetry.session_started(meta)
    LiveTelemetry.delegation_start(meta, delegation)
    LiveTelemetry.delegation_stop(meta, delegation, "completed", 1_200)
    LiveTelemetry.provider_error(meta, "moderation cut the reply")

    LiveTelemetry.call_stop(
      meta,
      %{
        voice_seconds: 62,
        voice_cost_millicents: 5_167,
        backend_turns: 2,
        accounting_complete: 1
      },
      :call_stop
    )

    phone = Map.put(meta, :endpoint, "phone:0d7f6a52")
    LiveTelemetry.phone_detached(phone)
    LiveTelemetry.phone_resumed(phone, 1_250)

    sync(server)

    rows =
      dir
      |> read_entries(:agent_event)
      |> Enum.filter(&String.starts_with?(&1["event"] || "", "voice_live_"))

    expected =
      Enum.map(LiveTelemetry.trace_event_definitions(), & &1.trace_event)

    assert Enum.map(rows, & &1["event"]) == expected
    assert Enum.all?(rows, &(&1["agent"] == "voice_live"))
    assert Enum.all?(rows, &(&1["session_id"] == "voice_live:1"))
    assert Enum.all?(rows, &(&1["parent_session"] == "main-4"))
    assert Enum.all?(rows, &(&1["engine"] == "openai_live"))
    assert Enum.all?(rows, &(&1["provider"] == "openai"))

    start_row = find_entry!(rows, &(&1["event"] == "voice_live_call_start"))
    assert start_row["max_duration_ms"] == 900_000

    stop_row = find_entry!(rows, &(&1["event"] == "voice_live_delegation_stop"))
    assert stop_row["turn_session_id"] == "voice_delegation_7"
    assert stop_row["revision"] == 1
    assert stop_row["status"] == "completed"
    assert stop_row["duration_ms"] == 1_200

    # The ledger is the call's whole cost record: flattened as numbers, never as
    # a rendered string, so a reader can sum a day of calls out of the JSONL.
    call_stop = find_entry!(rows, &(&1["event"] == "voice_live_call_stop"))
    assert call_stop["voice_seconds"] == 62
    assert call_stop["voice_cost_millicents"] == 5_167
    assert call_stop["backend_turns"] == 2
    assert call_stop["accounting_complete"] == 1
    assert call_stop["reason"] == "call_stop"
  end

  # M70 §09: a Grok call rides the same rows, told apart by the engine and
  # provider it names, and its ledger adds the billable text items, with no
  # vendor terminal usage to settle against.
  test "a Grok call's row names its engine and keeps its text items", %{
    dir: dir,
    server: server
  } do
    meta = %{
      session_id: "voice_live:2",
      engine: "xai_realtime",
      provider: "xai",
      model: "grok-voice-3.0",
      voice: "eve"
    }

    LiveTelemetry.call_stop(
      meta,
      %{
        voice_seconds: 60.0,
        voice_cost_millicents: 9_200,
        voice_text_items: 3,
        backend_turns: 1,
        accounting_complete: 0,
        user_turns: 2,
        generation_latency_ms_median: 640,
        generation_latency_ms_max: 900
      },
      :call_stop
    )

    sync(server)

    row =
      dir
      |> read_entries(:agent_event)
      |> entries_for_session("voice_live:2")
      |> find_entry!(&(&1["event"] == "voice_live_call_stop"))

    assert row["engine"] == "xai_realtime"
    assert row["provider"] == "xai"
    assert row["model"] == "grok-voice-3.0"
    assert row["voice_text_items"] == 3
    assert row["accounting_complete"] == 0
    assert row["user_turns"] == 2
    assert row["generation_latency_ms_median"] == 640
    assert row["generation_latency_ms_max"] == 900
  end

  # A call's gist (M56 §7) is a run of its own, and these three rows are its
  # only record besides its provider call: sizes and status, never content.
  test "every voice_gist bookend reaches the JSONL trace stream", %{dir: dir, server: server} do
    run = %{
      session_id: GistTelemetry.session_id("6f1c2a4e-9b3d-4c5e-8a7f-0123456789ab"),
      call_uuid: "6f1c2a4e-9b3d-4c5e-8a7f-0123456789ab"
    }

    GistTelemetry.run_start(run, %{
      tasks: 2,
      speech_bytes: 900,
      input_bytes: 1_100,
      tainted?: false
    })

    GistTelemetry.run_complete(run, %{duration_ms: 2_000, gist_bytes: 300})
    GistTelemetry.run_error(run, :timeout, 60_000)

    sync(server)

    rows =
      dir
      |> read_entries(:agent_event)
      |> Enum.filter(&String.starts_with?(&1["event"] || "", "voice_gist_"))

    assert Enum.map(rows, & &1["event"]) ==
             Enum.map(GistTelemetry.trace_event_definitions(), & &1.trace_event)

    assert Enum.all?(rows, &(&1["agent"] == "voice_gist"))
    assert Enum.all?(rows, &(&1["session_id"] == run.session_id))
    assert find_entry!(rows, &(&1["event"] == "voice_gist_run_start"))["input_bytes"] == 1_100
    assert find_entry!(rows, &(&1["event"] == "voice_gist_run_complete"))["gist_bytes"] == 300
    assert find_entry!(rows, &(&1["event"] == "voice_gist_run_error"))["error"] == "timeout"
  end

  # A computer-use session's only record is these five rows: nothing else says a
  # session started, that the operator took the seat back, or that the sidecar
  # died. A verb missing from `event_definitions/0` leaves no row and no error,
  # so the invariant is written over every event the emitter can produce.
  test "every computer_use lifecycle verb reaches the JSONL trace stream", %{
    dir: dir,
    server: server
  } do
    meta = %{
      session_id: "cua_abc",
      parent_session: "main-9",
      agent: "main",
      mode: :host,
      origin: :interactive
    }

    ComputerUseTelemetry.session_start(meta)
    ComputerUseTelemetry.session_pause(meta)
    ComputerUseTelemetry.session_resume(meta)
    ComputerUseTelemetry.session_complete(meta, %{actions: 7, duration_ms: 4_200})
    ComputerUseTelemetry.session_error(meta, {:sidecar_exited, 1})

    sync(server)

    rows =
      dir
      |> read_entries(:agent_event)
      |> Enum.filter(&String.starts_with?(&1["event"] || "", "computer_use_"))

    expected = Enum.map(ComputerUseTelemetry.trace_event_definitions(), & &1.trace_event)

    assert Enum.sort(Enum.map(rows, & &1["event"])) == Enum.sort(expected)
    assert Enum.all?(rows, &(&1["agent"] == "main"))
    assert Enum.all?(rows, &(&1["session_id"] == "cua_abc"))
    assert Enum.all?(rows, &(&1["parent_session"] == "main-9"))
    assert Enum.all?(rows, &(&1["mode"] == "host"))
    assert Enum.all?(rows, &(&1["origin"] == "interactive"))

    complete = find_entry!(rows, &(&1["event"] == "computer_use_session_complete"))
    assert complete["actions"] == 7
    assert complete["duration_ms"] == 4_200

    errored = find_entry!(rows, &(&1["event"] == "computer_use_session_error"))
    assert errored["reason"] =~ "sidecar_exited"
  end

  # The two correlation keys ride the ALWAYS-ON tool metadata (no content gate),
  # and the JSONL row is the only place a reader can join a turn's tool call to
  # the computer-use run it drove.
  test "a computer_use tool exec keeps its session id and outcome", %{dir: dir, server: server} do
    ToolTelemetry.exec(
      "computer_use",
      %{agent_name: "main", session_id: "main-9"},
      true,
      31,
      metadata: %{action: "click", cu_session: "cua_abc", outcome: "performed_unverified"}
    )

    sync(server)

    entry = find_entry!(read_entries(dir, :tool_exec), &(&1["tool"] == "computer_use"))
    assert entry["session_id"] == "main-9"
    assert entry["cu_session"] == "cua_abc"
    assert entry["outcome"] == "performed_unverified"
  end
end
