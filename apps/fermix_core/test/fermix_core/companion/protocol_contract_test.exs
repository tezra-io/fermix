defmodule FermixCore.Companion.ProtocolContractTest do
  @moduledoc """
  Guards the canonical wire-contract export under `priv/companion/` against the
  source of truth (`FermixCore.Companion.Protocol`). A downstream consumer
  (`fermix-macos`) vendors the schema and fixtures pinned by checksum, so if
  these drift from the module the app ships against a contract the daemon no
  longer speaks. It also holds the one chat vocabulary to itself: every chat
  event the mobile export shares has the same required fields in both.
  """

  use ExUnit.Case, async: true

  alias FermixCore.Checklists.Ops
  alias FermixCore.Checklists.Registry, as: ChecklistRegistry
  alias FermixCore.Companion.Protocol
  alias FermixCore.Cues.ProposalView
  alias FermixCore.ReplyBlocks
  alias FermixCore.Temporal.Card
  alias FermixCore.Temporal.Defaults
  alias FermixCore.Temporal.Registry
  alias FermixCore.Trips.Ops, as: TripOps
  alias FermixCore.Trips.Place
  alias FermixCore.Trips.Registry, as: TripRegistry
  alias FermixTestSupport.WireSchema

  @priv_dir Application.app_dir(:fermix_core, "priv/companion")
  @schema_path Path.join(@priv_dir, "protocol.schema.json")
  @protocol_path Path.join(@priv_dir, "PROTOCOL.md")
  @client_fixtures Path.join(@priv_dir, "fixtures/client_events.jsonl")
  @server_fixtures Path.join(@priv_dir, "fixtures/server_events.jsonl")
  @mobile_schema_path Application.app_dir(:fermix_core, "priv/mobile/protocol.schema.json")
  @mobile_server_fixtures Application.app_dir(
                            :fermix_core,
                            "priv/mobile/fixtures/server_events.jsonl"
                          )
  @mobile_protocol_path Application.app_dir(:fermix_core, "priv/mobile/PROTOCOL.md")
  @inert_keywords ~w($schema $id $defs title description)
  # The fields the phone's wire requires of a shared event beyond this wire's.
  # None since version 3, when this wire's `row` came to require `media_refs`.
  @phone_only_required %{}
  # The optional fields a shared event carries on this wire alone: what a
  # tool's start is doing, in the engine's words (version 6).
  @companion_only_fields %{"tool_event" => ["activity"]}
  # The events version 3 brought (M66): the media grant and the changed row.
  @version_3_client_events ~w(media_fetch media_release)
  @version_3_server_events ~w(row_updated media_path media_missing)
  # The events version 4 brought (M60 app surface §3.7): a mandate's proposals.
  @version_4_client_events ~w(proposal_answer)
  @version_4_server_events ~w(proposal proposal_resolved)
  # The events version 6 brought for the owner's lists (M85 §07).
  @version_6_list_client_events ~w(checklists_pull checklist_pull checklist_edit)
  @version_6_list_server_events ~w(checklists checklist)
  # The events version 7 brought: the owner's files, by path.
  @version_7_client_events ~w(attach_file)
  @version_7_server_events ~w(attach_status)
  # The events version 8 brought for the owner's trips (M89 §06).
  @version_8_trip_client_events ~w(trips_pull trip_pull trip_edit trip_share)
  @version_8_trip_server_events ~w(trips trip trip_shared)
  # The events version 9 brought: live dictation.
  @version_9_client_events ~w(
    dictation_start dictation_audio dictation_finish dictation_cancel
  )
  @version_9_server_events ~w(dictation_started dictation_text dictation_ended)
  # The events version 10 brought: a dictation that may be near.
  @version_10_client_events ~w(dictation_prepare dictation_release)
  # The fields a stop's place keeps (`Trips.Place`, C32).
  @trip_place_fields ~w(name location address apple_place_id source_url canonical_url categories)
  @trip_town_fields ~w(latitude longitude name radius_meters)
  # The characters an engine-minted id is made of (`Kept.Ids`): no i, l, o, u.
  @minted_trip_id ~r/\At[ri]_[0-9a-hjkmnp-tv-z]{10}\z/
  # The follow-up's fields of a card version 5 brought (M60_WATCHER_CODING_RUNS.md §6.2).
  @follow_up_fields ~w(asks offers_always_allow name instructions tools reports_to)
  # The echoes the Approvals section quotes, by the end each repeats: a
  # golden reply that echoes a card agrees with the card's golden end only if
  # it is one of these for that end. An expired card has no echo.
  @echoes_by_end %{
    "approved" => ["Approved.", "Approved. Fermix will not ask this again."],
    "denied" => ["Denied.", "Not sent: the command was not approved."]
  }

  setup_all do
    %{
      schema: @schema_path |> File.read!() |> Jason.decode!(),
      protocol: File.read!(@protocol_path)
    }
  end

  test "the schema's event enums match the protocol module", %{schema: schema} do
    assert schema["$defs"]["clientEvent"]["properties"]["type"]["enum"] ==
             Protocol.client_events()

    assert schema["$defs"]["serverEvent"]["properties"]["type"]["enum"] ==
             Protocol.server_events()
  end

  test "the schema's version window and line cap match the protocol module", %{schema: schema} do
    {min, max} = Protocol.supported_version_range()

    assert schema["x-protocol-version"] == Protocol.protocol_version()
    assert schema["x-supported-version-range"] == %{"min" => min, "max" => max}
    assert schema["x-max-line-bytes"] == Protocol.max_line_bytes()
  end

  # The document states the window in a table of its own.
  test "the versions PROTOCOL.md's table names are the module's", %{protocol: protocol} do
    {min, max} = Protocol.supported_version_range()

    for {field, version} <- [
          {"`protocol_version` (companion declares)", Protocol.protocol_version()},
          {"daemon `min_version`", min},
          {"daemon `max_version`", max}
        ] do
      assert protocol =~ "| #{field} | `#{version}` |\n"
    end
  end

  # A client below an event's version is never sent it (M56 §6), so the
  # export names that version where it is not 1, as the module does.
  test "each server event def names the version that brought it", %{schema: schema} do
    for type <- Protocol.server_events() do
      assert Map.get(schema["$defs"][type], "x-since-version", 1) ==
               Protocol.server_event_version(type),
             "#{type} names a different version than the protocol module"
    end
  end

  # A connection that sends an event newer than its hello declared is
  # refused, so the export names that version as the module does.
  test "each client event def names the version that brought it", %{schema: schema} do
    for type <- Protocol.client_events() do
      assert Map.get(schema["$defs"][type], "x-since-version", 1) ==
               Protocol.client_event_version(type),
             "#{type} names a different version than the protocol module"
    end
  end

  # M66: the grant and the changed row are version 3's, on this wire alone:
  # the phone's own `media_fetch` streams bytes rather than granting a file.
  test "the media grant and row_updated are version 3 events this wire does not share", %{
    schema: schema,
    protocol: protocol
  } do
    for type <- @version_3_client_events do
      assert Protocol.client_event_version(type) == 3, "#{type} is not a version 3 event"
      assert schema["$defs"][type]["x-since-version"] == 3
      refute type in Protocol.shared_client_events()
    end

    for type <- @version_3_server_events do
      assert Protocol.server_event_version(type) == 3, "#{type} is not a version 3 event"
      assert schema["$defs"][type]["x-since-version"] == 3
      refute type in Protocol.shared_server_events()
    end

    assert protocol =~ "### Version 3: phone-side media and rows that change"
    assert protocol =~ "streams the bytes"
  end

  # M60 app surface §3.7: the proposal events are version 4's, on this wire
  # alone until the phone's wire carries them, and only for the owner.
  test "the proposal events are version 4 events this wire does not share", %{
    schema: schema,
    protocol: protocol
  } do
    for type <- @version_4_client_events do
      assert Protocol.client_event_version(type) == 4, "#{type} is not a version 4 event"
      assert schema["$defs"][type]["x-since-version"] == 4
      refute type in Protocol.shared_client_events()
    end

    for type <- @version_4_server_events do
      assert Protocol.server_event_version(type) == 4, "#{type} is not a version 4 event"
      assert schema["$defs"][type]["x-since-version"] == 4
      refute type in Protocol.shared_server_events()
    end

    assert Protocol.owner_server_events() ==
             @version_4_server_events ++
               @version_6_list_server_events ++
               @version_8_trip_server_events ++ @version_9_server_events

    assert protocol =~ "### Version 4: proposals on the owner's devices"
    assert protocol =~ "## Proposals"

    assert String.replace(protocol, ~r/\s+/, " ") =~
             "Only the owner can answer a proposal, from the Fermix app or a paired phone."
  end

  # M60_WATCHER_CODING_RUNS.md §6.2: a watcher's follow-up card needs version
  # 5, since a version 4 client requires a mandate's call on every card; it is
  # answered and ended as a proposal is.
  test "a follow-up's card is version 5's, and only such a card needs it", %{
    schema: schema,
    protocol: protocol
  } do
    assert schema["$defs"]["followUpCard"]["x-since-version"] == 5

    assert schema["$defs"]["followUpCard"]["properties"] |> Map.keys() |> Enum.sort() ==
             Enum.sort(@follow_up_fields)

    goldens = @server_fixtures |> jsonl() |> Enum.filter(&(&1["type"] == "proposal"))
    {follow_ups, mandates} = Enum.split_with(goldens, &Map.has_key?(&1["proposal"], "follow_up"))

    assert Enum.map(follow_ups, & &1["proposal"]["follow_up"]["asks"]) == ["run"]
    assert Enum.map(follow_ups, & &1["proposal"]["follow_up"]["offers_always_allow"]) == [true]
    assert Enum.all?(follow_ups, &(Protocol.server_payload_version("proposal", &1) == 5))
    assert Enum.all?(mandates, &(Protocol.server_payload_version("proposal", &1) == 4))
    assert protocol =~ "### Version 5: a watcher's follow-ups on the owner's devices"
    assert protocol =~ "Every version 4 event, field and rule holds unchanged on version 5."
  end

  # Version 6 says what a turn is doing: the reasoning summary is a version 6
  # event this wire alone carries, and a tool's start carries its step's words,
  # additive, on every version, with goldens of both at the bounds the codec holds.
  test "what a turn is doing is version 6's, with goldens of both", %{
    schema: schema,
    protocol: protocol
  } do
    assert Protocol.server_event_version("reasoning") == 6
    assert schema["$defs"]["reasoning"]["x-since-version"] == 6
    refute "reasoning" in Protocol.shared_server_events()
    assert Protocol.server_event_version("tool_event") == 1

    text = schema["$defs"]["reasoning"]["properties"]["text"]
    activity = schema["$defs"]["tool_event"]["properties"]["activity"]
    assert text["x-max-bytes"] == Protocol.max_reasoning_bytes()
    assert activity["x-max-bytes"] == Protocol.max_activity_bytes()

    goldens = jsonl(@server_fixtures)
    assert Enum.any?(goldens, &(&1["type"] == "reasoning"))

    assert Enum.any?(
             goldens,
             &(&1["type"] == "tool_event" and &1["phase"] == "start" and
                 is_binary(&1["activity"]))
           )

    assert protocol =~ "### Version 6: what a turn is doing"
    assert protocol =~ "Every version 5 event, field and rule holds unchanged on version 6."
  end

  # Version 6 (M75 lean v1 §7) also says Always On's state changed. The notice
  # carries nothing, since the client reads `home.status` for what it is now,
  # and it is the same version 6, in the same window: no client below 6 is
  # ever sent it.
  test "home_status_changed is version 6's too and carries nothing", %{
    schema: schema,
    protocol: protocol
  } do
    assert Protocol.server_event_version("home_status_changed") == 6

    definition = schema["$defs"]["home_status_changed"]
    assert definition["x-since-version"] == 6
    assert definition["required"] == ["type"]
    assert Map.keys(definition["properties"]) == ["type"]

    goldens =
      @server_fixtures |> jsonl() |> Enum.filter(&(&1["type"] == "home_status_changed"))

    assert goldens == [%{"type" => "home_status_changed"}]

    assert protocol =~
             "### Version 6: what a turn is doing, the owner's lists, and Always On without polling"

    assert protocol =~ "Version 6 also lets an app stop asking for Always On's state on a timer."
    assert protocol =~ "## When Always On changes"
  end

  # M85 §07: the owner's lists are version 6 events of this wire, sent only to
  # the owner's connection, never in the phone's shared broadcast: a phone
  # reaches them over its list channel (M85 E4); the ops and bounds the schema
  # publishes are the engine's, and the goldens carry every op and shape.
  test "the owner's lists are version 6 events this wire does not share, with goldens", %{
    schema: schema,
    protocol: protocol
  } do
    defs = schema["$defs"]

    for type <- @version_6_list_client_events do
      assert Protocol.client_event_version(type) == 6, "#{type} is not a version 6 event"
      assert defs[type]["x-since-version"] == 6
      refute type in Protocol.shared_client_events()
    end

    for type <- @version_6_list_server_events do
      assert Protocol.server_event_version(type) == 6, "#{type} is not a version 6 event"
      assert defs[type]["x-since-version"] == 6
      refute type in Protocol.shared_server_events()
      assert type in Protocol.owner_server_events()
    end

    assert defs["checklistOp"]["properties"]["op"]["enum"] == ChecklistRegistry.device_ops()

    assert defs["checklist_edit"]["properties"]["client_msg_id"]["maxLength"] ==
             Protocol.max_checklist_msg_id()

    assert defs["checklists"]["properties"]["lists"]["maxItems"] == Ops.max_lists()
    assert defs["checklistList"]["properties"]["rows"]["maxItems"] == Ops.max_rows()

    edits = @client_fixtures |> jsonl() |> Enum.filter(&(&1["type"] == "checklist_edit"))

    assert edits |> Enum.map(& &1["op"]["op"]) |> MapSet.new() ==
             MapSet.new(ChecklistRegistry.device_ops())

    lists = @server_fixtures |> jsonl() |> Enum.filter(&(&1["type"] == "checklist"))
    assert Enum.any?(lists, &Map.has_key?(&1, "made"))
    assert Enum.any?(lists, &Map.has_key?(&1["list"], "removed"))
    assert Enum.any?(lists, &Map.has_key?(&1["list"], "removed_at"))

    assert Enum.any?(
             jsonl(@server_fixtures),
             &(&1["reason"] == "request_failed" and
                 &1["message"] == "That row is not in this list any more; pull the list again.")
           )

    flat = String.replace(protocol, ~r/\s+/, " ")
    assert protocol =~ "## Lists"
    assert flat =~ "Version 6 also brings the owner's lists"
    assert flat =~ "A phone carries the same events over its list channel on the mobile wire"
    assert flat =~ "**A phone's list channel.**"
    assert flat =~ "at most once per 100 ms"

    for op <- ChecklistRegistry.device_ops() do
      assert protocol =~ ~r/^\| `#{op}`|, `#{op}` \|/m, "PROTOCOL.md has no row for the #{op} op"
    end
  end

  # M89 §06: the owner's trips are the lists' family again on version 8, under
  # the lists' rules word for word, sent only to the owner's connection; the
  # ops and bounds the schema publishes are the engine's, and the goldens carry
  # every op, what a create and an add made, a duplicate, a refusal, every
  # shape of a row and the shared form.
  test "the owner's trips are version 8 events this wire does not share, with goldens", %{
    schema: schema,
    protocol: protocol
  } do
    defs = schema["$defs"]

    for type <- @version_8_trip_client_events do
      assert Protocol.client_event_version(type) == 8, "#{type} is not a version 8 event"
      assert defs[type]["x-since-version"] == 8
      refute type in Protocol.shared_client_events()
    end

    for type <- @version_8_trip_server_events do
      assert Protocol.server_event_version(type) == 8, "#{type} is not a version 8 event"
      assert defs[type]["x-since-version"] == 8
      refute type in Protocol.shared_server_events()
      assert type in Protocol.owner_server_events()
    end

    assert defs["tripOp"]["properties"]["op"]["enum"] == TripRegistry.device_ops()

    for type <- ~w(trip_edit trip_share) do
      assert defs[type]["properties"]["client_msg_id"]["maxLength"] == Protocol.max_trip_msg_id()
    end

    assert defs["trips"]["properties"]["trips"]["maxItems"] == TripOps.max_trips()
    assert defs["tripObject"]["properties"]["rows"]["maxItems"] == TripOps.max_rows()

    assert defs["tripPlace"]["properties"] |> Map.keys() |> Enum.sort() ==
             Enum.sort(@trip_place_fields)

    assert Enum.sort(defs["tripPlace"]["required"]) == ~w(location name)

    # M89: a day's town, the keys `Trips.Wire` writes, on a day alone.
    town = defs["tripTown"]
    assert town["properties"] |> Map.keys() |> Enum.sort() == @trip_town_fields
    assert Enum.sort(town["required"]) == @trip_town_fields
    assert town["properties"]["name"]["x-max-bytes"] == 120
    assert town["properties"]["radius_meters"]["minimum"] == 1
    assert defs["tripRow"]["properties"]["town"] == %{"$ref" => "#/$defs/tripTown"}

    edits = @client_fixtures |> jsonl() |> Enum.filter(&(&1["type"] == "trip_edit"))

    assert edits |> Enum.map(& &1["op"]["op"]) |> MapSet.new() ==
             MapSet.new(TripRegistry.device_ops())

    assert Enum.any?(edits, &match?(%{"op" => %{"op" => "restore", "title" => _}}, &1))
    assert Enum.any?(edits, &match?(%{"op" => %{"op" => "add", "place" => _}}, &1))
    assert Enum.any?(edits, &match?(%{"op" => %{"op" => "edit", "unplace" => true}}, &1))

    server = jsonl(@server_fixtures)
    trips = Enum.filter(server, &(&1["type"] == "trip"))
    assert_trip_goldens(trips, edits)

    shared = Enum.find(server, &(&1["type"] == "trip_shared"))
    assert shared["profile_id"] == "main"
    assert shared["text"] =~ "https://maps.apple.com/"

    assert Enum.any?(
             server,
             &(&1["type"] == "accepted" and &1["duplicate"] == true and
                 &1["client_msg_id"] in Enum.map(edits, fn edit -> edit["client_msg_id"] end))
           )

    assert Enum.any?(
             server,
             &(&1["reason"] == "request_failed" and
                 &1["message"] == "That row is not in this trip any more; pull the trip again." and
                 is_binary(&1["client_msg_id"]))
           )

    for id <- golden_trip_ids(jsonl(@client_fixtures) ++ server) do
      assert Regex.match?(@minted_trip_id, id), "#{id} is not an id the engine mints"
    end

    for place <- golden_trip_places(trips ++ edits), do: assert(Place.cut(place) == {:ok, place})

    assert_trips_documented(protocol)
  end

  defp assert_trip_goldens(trips, edits) do
    made = Enum.flat_map(trips, &Map.to_list(Map.get(&1, "made", %{})))
    rows = Enum.flat_map(trips, & &1["trip"]["rows"])
    stops = Enum.filter(rows, &(&1["kind"] == "stop"))
    sent = Map.new(edits, &{&1["client_msg_id"], &1["op"]["op"]})
    made_by = for {id, made_id} <- made, do: {sent[id], binary_part(made_id, 0, 3)}

    assert {"create", "tr_"} in made_by
    assert {"add", "ti_"} in made_by
    assert Enum.any?(stops, &(Map.has_key?(&1, "place") and Map.has_key?(&1, "leg_m")))
    assert Enum.any?(stops, &(not Map.has_key?(&1, "place")))
    assert Enum.any?(stops, &(&1["fixed"] == true and is_binary(&1["note"])))
    assert Enum.any?(rows, &(&1["kind"] == "day" and is_binary(&1["date"])))
    assert Enum.any?(rows, &(&1["kind"] == "day" and not Map.has_key?(&1, "text")))
    assert Enum.any?(trips, &Map.has_key?(&1["trip"], "removed_at"))
    assert Enum.any?(trips, &Map.has_key?(&1["trip"], "removed"))
    assert Enum.any?(trips, &(not Map.has_key?(&1["trip"], "starts_on")))

    days = Enum.filter(rows, &(&1["kind"] == "day"))
    assert Enum.any?(days, &Map.has_key?(&1, "town"))
    assert Enum.any?(days, &(not Map.has_key?(&1, "town")))
    refute Enum.any?(stops, &Map.has_key?(&1, "town"))

    for %{"town" => town} <- days do
      assert town |> Map.keys() |> Enum.sort() == @trip_town_fields
      assert is_integer(town["radius_meters"]) and town["radius_meters"] >= 1
    end

    removed = Enum.flat_map(trips, &Map.get(&1["trip"], "removed", []))
    refute Enum.any?(removed, &Map.has_key?(&1, "town"))
  end

  defp assert_trips_documented(protocol) do
    flat = String.replace(protocol, ~r/\s+/, " ")
    assert protocol =~ "## Trips"
    assert flat =~ "Version 8 also brings the owner's trips"
    assert flat =~ "at most once per 100 ms"

    for section <- ["## Lists", "## Trips"] do
      [_before, rest] = String.split(protocol, section <> "\n", parts: 2)
      [body | _after] = String.split(rest, "\n## ", parts: 2)

      assert String.replace(body, ~r/\s+/, " ") =~ "A `client_msg_id` names one edit of any kind",
             "#{section} does not say a client_msg_id names one edit of any kind"
    end

    [_before, trips] = String.split(protocol, "## Trips\n", parts: 2)

    # A phone's list channel carries the trips too, from version 8 (M89 §06).
    [section | _after] = String.split(trips, "\n## ", parts: 2)
    section = String.replace(section, ~r/\s+/, " ")
    assert flat =~ "A phone carries the trips' events over its list channel on the mobile wire"
    assert section =~ "**A phone's list channel.**"

    # M89: what a day's town is, when it is absent, and that no client geocodes.
    assert section =~ "`town` only once the near in force for it is found"
    assert section =~ "never borrows the trip's"
    assert section =~ "the found place's own point"
    assert section =~ "a scale, never a search's bounds"
    assert section =~ "No client geocodes"
    assert section =~ "and the widest town on every day"
    assert section =~ ~s(made via the phone \(`made_via: "phone"`\))

    for op <- TripRegistry.device_ops() do
      assert trips =~ ~r/^\| `#{op}`|, `#{op}` \|/m, "PROTOCOL.md has no row for the #{op} op"
    end
  end

  # Version 7: the owner's files cross by path, on this wire alone (the
  # phone's uploads stream their bytes), taken from and sent to the owner's
  # connection; the hello carries the inbox and the command palette, both
  # additive, with goldens of every shape the Mac app builds against.
  test "the owner's files are version 7 events this wire does not share, with goldens", %{
    schema: schema,
    protocol: protocol
  } do
    defs = schema["$defs"]

    for type <- @version_7_client_events do
      assert Protocol.client_event_version(type) == 7, "#{type} is not a version 7 event"
      assert defs[type]["x-since-version"] == 7
      refute type in Protocol.shared_client_events()
    end

    for type <- @version_7_server_events do
      assert Protocol.server_event_version(type) == 7, "#{type} is not a version 7 event"
      assert defs[type]["x-since-version"] == 7
      refute type in Protocol.shared_server_events()
    end

    attach = defs["attach_file"]["properties"]
    assert attach["kind"]["enum"] == Protocol.attach_kinds()
    assert attach["mime"]["x-max-bytes"] == Protocol.max_attach_field_bytes()
    assert attach["name"]["x-max-bytes"] == Protocol.max_attach_field_bytes()
    refute Map.has_key?(attach, "path")
    assert defs["attach_status"]["properties"]["status"]["enum"] == ["present"]
    assert defs["error"]["properties"]["attach_id"] == attach["attach_id"]

    hello = defs["server_hello"]
    refute "commands" in hello["required"]
    refute "attachments" in hello["required"]
    assert hello["properties"]["commands"]["items"] == %{"$ref" => "#/$defs/commandDescriptor"}
    assert Enum.sort(hello["properties"]["attachments"]["required"]) == ~w(dir max_bytes)

    client = jsonl(@client_fixtures)
    server = jsonl(@server_fixtures)

    assert Enum.any?(server, &(&1["type"] == "server_hello" and is_map(&1["attachments"])))
    assert Enum.all?(server, &(&1["type"] != "server_hello" or &1["commands"] != []))
    assert Enum.any?(client, &(&1["type"] == "attach_file" and Map.has_key?(&1, "name")))
    assert Enum.any?(client, &(&1["type"] == "attach_file" and not Map.has_key?(&1, "name")))
    assert Enum.any?(client, &(&1["type"] == "msg" and &1["attach_ids"] != []))

    assert Enum.any?(
             client,
             &(&1["type"] == "msg" and &1["attach_ids"] != [] and &1["text"] == "")
           )

    assert Enum.any?(server, &(&1["type"] == "attach_status"))

    assert Enum.any?(
             server,
             &(&1["reason"] == "request_failed" and is_binary(&1["attach_id"]) and
                 &1["message"] =~ "Fermix takes files of up to")
           )

    assert Enum.any?(
             server,
             &(&1["type"] == "row" and &1["role"] == "user" and &1["kind"] == "media" and
                 &1["media_refs"] != [])
           )

    flat = String.replace(protocol, ~r/\s+/, " ")
    assert protocol =~ "### Version 7: files the owner attaches"
    assert protocol =~ "Every version 6 event, field and rule holds unchanged on version 7."
    assert protocol =~ "## Attachments"
    assert flat =~ "removes `<dir>/<attach_id>` before it answers"
    assert flat =~ "There is no path field."
  end

  # Version 9: live dictation, this wire's alone, with goldens of every shape
  # the Mac app builds against and the bounds the codec holds.
  test "live dictation is version 9's, which this wire does not share, with goldens", %{
    schema: schema,
    protocol: protocol
  } do
    defs = schema["$defs"]

    for type <- @version_9_client_events do
      assert Protocol.client_event_version(type) == 9, "#{type} is not a version 9 event"
      assert defs[type]["x-since-version"] == 9
      refute type in Protocol.shared_client_events()
    end

    for type <- @version_9_server_events do
      assert Protocol.server_event_version(type) == 9, "#{type} is not a version 9 event"
      assert defs[type]["x-since-version"] == 9
      refute type in Protocol.shared_server_events()
    end

    audio = defs["dictation_audio"]["properties"]["audio"]
    longest = :binary.copy(<<0>>, Protocol.max_dictation_audio_bytes())
    assert audio["x-max-decoded-bytes"] == byte_size(longest)
    assert audio["maxLength"] == byte_size(Base.encode64(longest))

    text = defs["dictation_text"]["properties"]["text"]
    assert text["x-max-bytes"] == Protocol.max_dictation_text_bytes()

    ended = defs["dictation_ended"]["properties"]
    assert ended["reason"]["enum"] == Protocol.dictation_reasons()
    assert ended["action"]["enum"] == ["voice_settings"]

    server = jsonl(@server_fixtures)
    ends = Enum.filter(server, &(&1["type"] == "dictation_ended"))
    assert Enum.map(ends, & &1["reason"]) == Protocol.dictation_reasons()
    for type <- @version_9_server_events, do: assert(Enum.any?(server, &(&1["type"] == type)))

    [_before, section] = String.split(protocol, "\n## Dictation\n", parts: 2)
    [section, _after] = String.split(section, "\n## Errors\n", parts: 2)
    for reason <- Protocol.dictation_reasons(), do: assert(section =~ "| `#{reason}` |")
    assert section =~ "24,576 bytes"

    assert protocol =~ "### Version 9: live dictation"
    flat = String.replace(protocol, ~r/\s+/, " ")
    assert flat =~ "Every version 8 event, field and rule holds unchanged on version 9"
    assert flat =~ "window is {7, 9}"
  end

  # Version 10: this wire's alone too, two events with no field and no answer.
  test "the connection opened ahead of a dictation is version 10's, with goldens", %{
    schema: schema,
    protocol: protocol
  } do
    client = jsonl(@client_fixtures)

    for type <- @version_10_client_events do
      assert Protocol.client_event_version(type) == 10, "#{type} is not a version 10 event"
      assert schema["$defs"][type]["x-since-version"] == 10
      assert schema["$defs"][type]["required"] == ["type"]
      refute type in Protocol.shared_client_events()
      assert %{"type" => type} in client
    end

    assert %{"type" => "client_hello", "protocol_version" => 10} in client

    assert protocol =~ "### Version 10: a dictation that starts at once"
    flat = String.replace(protocol, ~r/\s+/, " ")
    assert flat =~ "Every version 9 event, field and rule holds unchanged on version 10"
    assert flat =~ "window is {7, 10}"
    assert flat =~ "Until the start no sound goes to the provider and none is asked of the client"
  end

  # The schema names every field of the card the engine builds, and bounds the
  # outside text as the codec does; the golden cards are the engine's shape.
  test "the proposal card's schema is the card Cues.ProposalView builds", %{schema: schema} do
    card_def = schema["$defs"]["proposalCard"]

    built =
      ProposalView.compact_card(%{
        id: "cpr_1",
        state: "confirmed",
        mandate: "release-issues",
        tool: "github_create_issue",
        job_id: "release_issues",
        job_name: "release issues",
        watcher: "release-watch",
        source_ref: "eng-blogs",
        created_at: ~U[2026-10-10 12:00:00Z],
        expires_at: ~U[2026-10-10 12:30:00Z],
        decided_at: ~U[2026-10-10 12:01:00Z],
        decided_from: "companion",
        result_status: "ok",
        args_json: ~s({"title":"Phoenix 2.0"}),
        received_at: ~U[2026-10-10 11:59:00Z],
        occurred_at: ~U[2026-10-10 11:58:30Z],
        snapshot: ~s({"type":"release","subject":"phoenix","text":"Phoenix 2.0 is out."}),
        decision_reason: "a Phoenix release"
      })

    assert built |> Map.keys() |> Enum.map(&Atom.to_string/1) |> Enum.sort() ==
             card_def["properties"] |> Map.keys() |> Enum.sort()

    assert built.outside |> Map.keys() |> Enum.map(&Atom.to_string/1) |> Enum.sort() ==
             card_def["properties"]["outside"]["properties"] |> Map.keys() |> Enum.sort()

    assert [%{name: "title", value: "Phoenix 2.0"}] = built.outside.args

    assert built.task |> Map.keys() |> Enum.map(&Atom.to_string/1) |> Enum.sort() ==
             card_def["properties"]["task"]["properties"] |> Map.keys() |> Enum.sort()

    assert built.outside.cue |> Map.keys() |> Enum.map(&Atom.to_string/1) |> Enum.sort() ==
             schema["$defs"]["proposalCue"]["properties"] |> Map.keys() |> Enum.sort()

    outside = card_def["properties"]["outside"]["properties"]
    assert outside["args_text"]["maxLength"] == Protocol.max_proposal_args_chars()
    assert Protocol.max_proposal_args_chars() == ProposalView.max_args_chars()

    assert schema["$defs"]["proposal_resolved"]["properties"]["result_text"]["maxLength"] ==
             Protocol.max_proposal_result_chars()

    goldens = @server_fixtures |> jsonl() |> Enum.filter(&(&1["type"] == "proposal"))
    assert Enum.any?(goldens, &Map.has_key?(&1["proposal"]["outside"], "cue"))
    refute Enum.all?(goldens, &Map.has_key?(&1["proposal"]["outside"], "cue"))

    for %{"proposal" => golden} <- goldens do
      assert Map.keys(golden) -- Map.keys(card_def["properties"]) == []
      assert card_def["required"] -- Map.keys(golden) == []
    end
  end

  test "the schema publishes the managed media files' budget and grace", %{
    schema: schema,
    protocol: protocol
  } do
    assert schema["x-media-budget-bytes"] == Protocol.media_budget_bytes()
    assert schema["x-media-release-grace-s"] == Protocol.media_release_grace_s()

    [_before, files] = String.split(protocol, "## Managed media files", parts: 2)
    assert files =~ "#{div(Protocol.media_budget_bytes(), 1_024 * 1_024)} MiB"
    assert files =~ "#{Protocol.media_release_grace_s()} s"
  end

  test "every per-event def is reachable from a discriminator" do
    raw = File.read!(@schema_path)
    schema = Jason.decode!(raw)

    for name <- Map.keys(schema["$defs"]) -- ["clientEvent", "serverEvent"] do
      assert raw =~ "#/$defs/#{name}", "schema def #{name} is defined but never referenced"
    end
  end

  test "the limits the daemon enforces are the ones the schema publishes", %{schema: schema} do
    defs = schema["$defs"]

    assert defs["history_pull"]["properties"]["limit"]["maximum"] == Protocol.max_history_limit()
    assert defs["history_search"]["properties"]["limit"]["maximum"] == Protocol.max_search_limit()

    assert defs["history_search"]["properties"]["query"]["maxLength"] ==
             Protocol.max_query_length()

    # Since version 7 a message may name files, as the phone's does.
    assert defs["msg"]["properties"]["attach_ids"] == %{
             "type" => "array",
             "items" => %{"type" => "string", "minLength" => 1}
           }
  end

  test "each event def requires what the codec requires", %{schema: schema} do
    defs = schema["$defs"]

    for {type, payload} <- minimal_client_payloads(), field <- Map.keys(payload) do
      assert field in defs[type]["required"], "schema #{type} does not require #{field}"

      assert {:error, _reason} =
               Protocol.validate_client_payload(type, Map.delete(payload, field))
    end

    for {type, payload} <- fixture_payloads(@server_fixtures), type != "server_hello" do
      for field <- defs[type]["required"] -- ["type"] do
        assert {:error, {:missing_field, ^field}} =
                 Protocol.validate_server_payload(type, Map.delete(payload, field)),
               "codec accepts #{type} without #{field}"
      end
    end
  end

  test "the shared chat events have one shape on both wires", %{schema: schema} do
    mobile = @mobile_schema_path |> File.read!() |> Jason.decode!()

    for type <- Protocol.shared_client_events() ++ Protocol.shared_server_events() do
      companion_required = schema["$defs"][type]["required"] -- ["type"]
      mobile_required = mobile["$defs"][type]["required"] -- ["v", "t", "seq"]

      assert Enum.sort(companion_required ++ Map.get(@phone_only_required, type, [])) ==
               Enum.sort(mobile_required),
             "#{type} requires different fields on the two wires"
    end

    for type <- Protocol.shared_server_events() do
      companion =
        Map.drop(schema["$defs"][type]["properties"], ["type" | companion_only(type)])

      phone = Map.take(mobile["$defs"][type]["properties"], Map.keys(companion))

      assert phone == companion, "#{type} bounds a shared field differently on the two wires"

      for field <- companion_only(type) do
        refute Map.has_key?(mobile["$defs"][type]["properties"], field),
               "#{type}.#{field} is this wire's alone, yet the phone's wire publishes it"
      end
    end
  end

  test "a timeline row has one exported shape on both wires", %{schema: schema} do
    mobile = @mobile_schema_path |> File.read!() |> Jason.decode!()

    for def <-
          ~w(mediaRef linkPreviewCard replyBlock placesBlock place checklistsBlock checklistRef
             eventsBlock eventCard tripsBlock tripRef choicesBlock emailDraftsBlock emailDraft
             emailAddress commandDescriptor) do
      assert schema["$defs"][def] == mobile["$defs"][def], "#{def} differs between the wires"
    end

    # Only the phone's wire cuts a message past its 1 MiB event cap.
    phone_message =
      update_in(mobile["$defs"]["historyMessage"], ["properties"], &Map.delete(&1, "truncated"))

    assert schema["$defs"]["historyMessage"] == phone_message
  end

  # An answer that only repeats how an approval card ended names the card by
  # its `approval_id`, additive and optional on every version and on both
  # wires alike: on its row, its text_done and its history message, with a
  # golden row and a golden history message that echo a golden card by the
  # id a golden `approval_resolved` ends it by, in words that repeat that end.
  test "a reply that only echoes a card's end names the card, with goldens", %{
    schema: schema,
    protocol: protocol
  } do
    mobile = @mobile_schema_path |> File.read!() |> Jason.decode!()
    approval_id = schema["$defs"]["approval"]["properties"]["approval_id"]

    # The id is a card's, bounded as the card and its end bound it, on both
    # wires alike.
    for wire <- [schema, mobile], card <- ~w(approval approval_resolved) do
      assert wire["$defs"][card]["properties"]["approval_id"] == approval_id
    end

    for wire <- [schema, mobile], def <- ~w(row text_done historyMessage) do
      assert wire["$defs"][def]["properties"]["echoes_approval"] == approval_id,
             "#{def} publishes echoes_approval unlike a card's approval_id"

      refute "echoes_approval" in wire["$defs"][def]["required"]
    end

    goldens = jsonl(@server_fixtures)
    cards = for %{"type" => "approval", "approval_id" => id} <- goldens, do: id

    ends =
      for %{"type" => "approval_resolved", "approval_id" => id, "outcome" => outcome} <- goldens,
          reduce: %{},
          do: (acc -> Map.update(acc, id, [outcome], &[outcome | &1]))

    # Every live event that names a card, a `row` and a `text_done` alike, and
    # every paged message.
    live =
      for %{"type" => type, "echoes_approval" => id} = event <- goldens,
          do: {type, id, Map.fetch!(event, "text")}

    paged =
      for %{"type" => "history_page", "messages" => messages} <- goldens,
          %{"echoes_approval" => id, "content" => text} <- messages,
          do: {id, text}

    assert "row" in Enum.map(live, &elem(&1, 0)), "no golden row echoes a card"
    assert paged != [], "no golden history message echoes a card"
    echoes = Enum.map(live, fn {_type, id, text} -> {id, text} end) ++ paged
    assert Enum.flat_map(echoes, fn {id, text} -> echo_problems(id, text, cards, ends) end) == []

    approvals = section(protocol, "## Approvals")
    for {_end, echoes} <- @echoes_by_end, echo <- echoes, do: assert(approvals =~ "`#{echo}`")
    assert approvals =~ "carry `echoes_approval`: the card's `approval_id`"
    assert approvals =~ "never its token"
    assert approvals =~ "the `approval_id` its `approval_resolved` carried"
    assert approvals =~ "receives that end before the row or `text_done` that echoes the card"
    assert approvals =~ "never draws the row and then takes it away"

    assert approvals =~
             "That order rests on the daemon being one node: the answer's resolution " <>
               "(`Approvals.resolve`) is a call that returns only after it has sent the end " <>
               "to each Mac connection and cast it to the registry that relays events to the " <>
               "phones (`DeviceRegistry`)"

    assert approvals =~ "after the call returns, from another process"
    assert approvals =~ "A reply whose card's end the daemon could not announce names no card"

    assert approvals =~
             "A client may hide a row whose `echoes_approval` names a card it holds ended, " <>
               "with one exception: a card that carried `always_command` and ended " <>
               "`approved` through an answer this client did not send"

    assert approvals =~
             "That client draws the row, because the reply may be the only place it learns " <>
               "the question is switched off"

    assert approvals =~
             "an Always allow and a plain approval both end such a card `approved`, and " <>
               "only the reply, `Approved. Fermix will not ask this again.`, tells them apart"

    assert approvals =~
             "A client that sent the answer itself knows which one it sent, and may hide the row"

    refute approvals =~ "says what the row says"

    assert approvals =~
             "A client that hides such a row hides it whenever that becomes true, whichever " <>
               "of the two it got first: a row it holds before the card's end shows only " <>
               "until the end arrives"

    assert approvals =~
             "leaves it out of everything it derives from rows: the chat list's last line, " <>
               "the unread count and a notification's words"

    assert approvals =~ "no client refuses one"

    assert approvals =~
             "A `search_results` hit carries no `echoes_approval`: a client hides a hit only " <>
               "through the row it holds at the hit's `server_seq`"

    assert approvals =~ "says more than the card's end"
    assert approvals =~ "`echoes_approval` needs no version"
    assert section(protocol, "### Timeline shapes") =~ "`echoes_approval`"
  end

  # The user's row that answered a card names the card it answered: the
  # card's own words and its end, on a history message alone, on both wires
  # alike, with goldens that name a golden card and repeat its golden end.
  test "a row that answered a card carries the card, with goldens", %{
    schema: schema,
    protocol: protocol
  } do
    mobile = @mobile_schema_path |> File.read!() |> Jason.decode!()
    shape = schema["$defs"]["answeredApproval"]
    assert mobile["$defs"]["answeredApproval"] == shape

    for wire <- [schema, mobile] do
      message = wire["$defs"]["historyMessage"]

      assert message["properties"]["answers_approval"] == %{
               "$ref" => "#/$defs/answeredApproval"
             }

      refute "answers_approval" in message["required"]
      refute Map.has_key?(wire["$defs"]["row"]["properties"], "answers_approval")

      assert shape["properties"]["outcome"] ==
               wire["$defs"]["approval_resolved"]["properties"]["outcome"]
    end

    refute Map.has_key?(shape["properties"], "token")

    for {path, type} <- [{@server_fixtures, "type"}, {@mobile_server_fixtures, "t"}] do
      goldens = jsonl(path)

      cards =
        for %{^type => "approval"} = card <- goldens, into: %{}, do: {card["approval_id"], card}

      ends =
        for %{^type => "approval_resolved"} = ended <- goldens,
            do: {ended["approval_id"], ended["outcome"]}

      answered =
        for %{^type => "history_page", "messages" => messages} <- goldens,
            %{"answers_approval" => answer} = message <- messages,
            do: {message, answer}

      assert Enum.sort(for {_message, answer} <- answered, do: answer["kind"]) ==
               ["sandbox", "skill"]

      for {message, answer} <- answered do
        card = Map.fetch!(cards, answer["approval_id"])
        assert message["role"] == "user"
        assert :ok = Protocol.validate_answered_approval(answer)

        assert Map.take(answer, ~w(kind text detail)) == Map.take(card, ~w(kind text detail))
        assert {answer["approval_id"], answer["outcome"]} in ends
        assert Map.get(answer, "always", false) == (message["content"] == card["always_command"])
        refute Jason.encode!(answer) =~ card["token"]
      end
    end

    approvals = section(protocol, "## Approvals")
    assert approvals =~ "its `history_page` message carries `answers_approval`"
    assert approvals =~ "The token is not in it"
    assert approvals =~ "says so with a `row_updated`, sent after the card's `approval_resolved`"
    assert approvals =~ "`history_search` finds no row that carries it"
    assert approvals =~ "`answers_approval` needs no version"
    assert section(protocol, "### Timeline shapes") =~ "`answers_approval`"
    assert section(protocol, "## When a row changes") =~ "`answers_approval`"
  end

  # M56 §6: additive and optional on version 1, as a history message carries
  # them; a Live call's row is drawn from them.
  test "the Mac's row publishes kind and metadata, and a golden row carries a call", %{
    schema: schema,
    protocol: protocol
  } do
    row = schema["$defs"]["row"]

    for field <- ~w(kind metadata) do
      assert row["properties"][field] == schema["$defs"]["historyMessage"]["properties"][field]
      refute field in row["required"]
    end

    golden = @server_fixtures |> jsonl() |> Enum.find(&get_in(&1, ["metadata", "call"]))

    assert %{"type" => "row", "kind" => "text", "metadata" => %{"call" => call}} = golden
    assert :ok = Protocol.validate_call_metadata(call)
    assert call["event"] == "shared"

    # The same row as history pages it, the shape every client reads it in.
    paged =
      @server_fixtures
      |> jsonl()
      |> Enum.filter(&(&1["type"] == "history_page"))
      |> Enum.flat_map(& &1["messages"])
      |> Enum.find(&get_in(&1, ["metadata", "call"]))

    assert %{"role" => "assistant", "kind" => "text", "media_refs" => []} = paged
    assert paged["metadata"]["call"] == call
    assert paged["content"] == golden["text"]

    [_before, calls] = String.split(protocol, "### A Live call's rows", parts: 2)

    for key <- ~w(uuid event task_id revision state duration_s voice_cost_cents accounting) do
      assert calls =~ "| `#{key}` |", "PROTOCOL.md has no row for call.#{key}"
    end

    refute protocol =~ "This wire's `row` is unchanged"
  end

  # A message a scheduled job's or a cue's run sent names where it came from in
  # its row's metadata, additive and on every version, with a golden of each
  # kind as a `row` and as a history page carries it.
  test "a job's or a cue's message names where it came from, with goldens of both kinds", %{
    schema: schema,
    protocol: protocol
  } do
    goldens = jsonl(@server_fixtures)
    rows = Enum.filter(goldens, &(&1["type"] == "row"))

    paged =
      goldens
      |> Enum.filter(&(&1["type"] == "history_page"))
      |> Enum.flat_map(& &1["messages"])

    origins = for row <- rows ++ paged, origin = get_in(row, ["metadata", "origin"]), do: origin

    for origin <- origins, do: assert(:ok = Protocol.validate_origin_metadata(origin))

    for kind <- ~w(job cue) do
      assert Enum.any?(rows, &(get_in(&1, ["metadata", "origin", "kind"]) == kind)),
             "no golden row carries a #{kind} origin"
    end

    assert Enum.any?(paged, &get_in(&1, ["metadata", "origin"])),
           "no golden history page carries an origin"

    [_before, section] = String.split(protocol, "### Where a message came from", parts: 2)
    [section | _rest] = String.split(section, "\n## ", parts: 2)

    for key <- ~w(kind name), do: assert(section =~ "| `#{key}` |")
    assert section =~ "`cues.status`"
    assert protocol =~ "carries `metadata.origin` (see *Where a message came from*)"
    assert schema["$defs"]["row"]["description"] =~ "metadata.origin"
  end

  # M66: a row carries the history message's media refs, always, and its link
  # previews when it has one, on every version, so a new row needs no read.
  test "every golden row carries its media refs, one a voice note, one a picture and a preview",
       %{schema: schema} do
    rows = @server_fixtures |> jsonl() |> Enum.filter(&(&1["type"] == "row"))

    assert Enum.all?(rows, &is_list(&1["media_refs"]))

    assert Enum.any?(
             rows,
             &match?([%{"kind" => "audio", "mime" => "audio/ogg"}], &1["media_refs"])
           )

    assert Enum.any?(rows, fn row ->
             row["media_refs"] != [] and match?([%{"image_ref" => _ref}], row["link_previews"])
           end)

    row = schema["$defs"]["row"]
    message = schema["$defs"]["historyMessage"]["properties"]

    for field <- ~w(media_refs link_previews) do
      assert row["properties"][field] == message[field], "row #{field} is not the message's"
    end

    assert "media_refs" in row["required"]
    refute "link_previews" in row["required"]
  end

  # A reply that finishes while a client watches says when its row was written:
  # `text_done.ts` is that row's time in the form its `row` and its history
  # message carry, so the client needs no history read for it. This daemon
  # always sends it; an older one in the same window does not, so the schema
  # leaves it optional and the codec takes a text_done without it.
  test "a reply's text_done carries its row's time, as its row and history do", %{
    schema: schema,
    protocol: protocol
  } do
    done_def = schema["$defs"]["text_done"]
    assert done_def["properties"]["ts"] == schema["$defs"]["row"]["properties"]["ts"]
    refute "ts" in done_def["required"]

    server = jsonl(@server_fixtures)
    stored = stored_times(server)
    dones = Enum.filter(server, &(&1["type"] == "text_done"))
    assert dones != []

    for done <- dones, payload = Map.delete(done, "type") do
      assert is_binary(done["ts"]), "golden text_done #{done["server_seq"]} carries no ts"
      assert Map.get(stored, done["server_seq"], done["ts"]) == done["ts"]
      assert :ok = Protocol.validate_server_payload("text_done", payload)
      assert :ok = Protocol.validate_server_payload("text_done", Map.delete(payload, "ts"))

      assert {:error, _reason} =
               Protocol.validate_server_payload("text_done", Map.put(payload, "ts", ""))
    end

    assert Enum.any?(dones, &Map.has_key?(stored, &1["server_seq"])),
           "no golden text_done shares its seq with a golden row or history message"

    assert protocol =~
             "| `text_done` | `turn_id`, `server_seq`, `text`; `ts?`, `blocks[]?`, " <>
               "`echoes_approval?` |"
  end

  # M72 §8.3: a reply's blocks have one shape wherever the reply is carried, the
  # caps are the ones the builder keeps, and a golden of each is exactly what
  # the builder makes of its places for its text.
  test "a reply's blocks have one shape on text_done, row and history, with goldens", %{
    schema: schema,
    protocol: protocol
  } do
    defs = schema["$defs"]
    blocks = defs["historyMessage"]["properties"]["blocks"]

    for type <- ~w(text_done row) do
      assert defs[type]["properties"]["blocks"] == blocks, "#{type} blocks differ from history"
      refute "blocks" in defs[type]["required"]
    end

    assert blocks["maxItems"] == length(ReplyBlocks.types())
    assert defs["replyBlock"]["properties"]["type"]["enum"] == ReplyBlocks.types()
    assert defs["placesBlock"]["properties"]["places"]["maxItems"] == ReplyBlocks.max_places()
    assert defs["place"]["properties"]["categories"]["maxItems"] == ReplyBlocks.max_categories()

    server = jsonl(@server_fixtures)
    done = Enum.find(server, &(&1["type"] == "text_done" and Map.has_key?(&1, "blocks")))

    paged =
      server
      |> Enum.filter(&(&1["type"] == "history_page"))
      |> Enum.flat_map(& &1["messages"])
      |> Enum.find(&Map.has_key?(&1, "blocks"))

    assert %{"blocks" => [%{"type" => "places", "places" => [_ | _] = places}]} = done
    assert paged["blocks"] == done["blocks"]
    assert paged["content"] == done["text"]
    assert ReplyBlocks.build(done["text"], Enum.map(places, &record/1)) == done["blocks"]

    [_before, section] = String.split(protocol, "## Blocks under a reply", parts: 2)
    assert section =~ "skips a block `type` it does not know"
    assert section =~ "no version bump"
  end

  # M72 §14.1: an Apple Maps place adds its identifier, optional and additive,
  # and its golden is exactly what the builder makes of the search's records.
  test "an Apple Maps place's golden carries its identifier and is the builder's own", %{
    schema: schema,
    protocol: protocol
  } do
    place = schema["$defs"]["place"]

    assert place["properties"]["apple_place_id"] == %{"type" => "string", "minLength" => 1}
    refute "apple_place_id" in place["required"]

    done =
      @server_fixtures
      |> jsonl()
      |> Enum.find(
        &get_in(&1, ["blocks", Access.at(0), "places", Access.at(0), "apple_place_id"])
      )

    assert %{"type" => "text_done", "blocks" => [%{"places" => [_ | _] = places}]} = done
    assert ReplyBlocks.build(done["text"], Enum.map(places, &record/1)) == done["blocks"]
    assert :ok = Protocol.validate_server_payload("text_done", Map.delete(done, "type"))

    for golden <- places do
      assert golden["source_url"] ==
               "https://maps.apple.com/place?place-id=" <> golden["apple_place_id"]
    end

    [_before, section] = String.split(protocol, "## Blocks under a reply", parts: 2)
    assert section =~ "`apple_place_id`"
  end

  # EVENTS_DRAWN_AS_CARDS §04: version 8 is the version in which a row may
  # carry a block type beyond places and checklists; it brings `events`, one
  # card an event, and a golden of each form a client decodes: one stored
  # event with reminders, an agenda with a yearly event and one with no
  # time, a cancelled one and a snoozed one, each the card the engine makes.
  test "a reply's events are version 8's block, with a golden of each form", %{
    schema: schema,
    protocol: protocol
  } do
    defs = schema["$defs"]
    assert defs["eventsBlock"]["x-since-versions"] == %{"companion" => 8, "mobile" => 3}
    assert defs["eventsBlock"]["properties"]["events"]["maxItems"] == ReplyBlocks.max_events()
    assert "events" in defs["replyBlock"]["properties"]["type"]["enum"]

    blocks = golden_event_blocks(jsonl(@server_fixtures))
    cards = Enum.flat_map(blocks, & &1["events"])

    for block <- blocks do
      assert ReplyBlocks.events(Enum.map(block["events"], &{:event, &1})) == [block]
    end

    for card <- cards, do: assert(byte_size(Jason.encode!(card)) < 400, card["title"])
    assert Enum.sort(Enum.uniq(cards)) == Enum.sort(Enum.uniq(engine_cards()))

    assert Enum.any?(cards, &match?(%{"change" => "stored", "reminds" => _, "rings" => _}, &1))
    assert Enum.any?(blocks, &(length(&1["events"]) > 2))
    assert Enum.any?(cards, &(&1["yearly"] == true and not Map.has_key?(&1, "time")))
    assert Enum.any?(cards, &(&1["kind"] == "deadline" and not Map.has_key?(&1, "time")))

    assert Enum.any?(
             cards,
             &(&1["change"] == "cancelled" and not Map.has_key?(&1, "reminds"))
           )

    assert Enum.any?(cards, &(&1["change"] == "snoozed" and &1["reminds"] =~ ~r/\Aagain on /))

    assert protocol =~ "### Version 8: a reply's events, and blocks that can grow"
    [_before, blocks_section] = String.split(protocol, "## Blocks under a reply", parts: 2)
    assert blocks_section =~ "### Which blocks a client draws"
    assert blocks_section =~ "drawn from the"
    assert blocks_section =~ "that pulled its index"
  end

  # One filter where rows leave: a connection on version 7 is sent only the
  # types its version carries, so the goldens' events reach it without them.
  test "a version 7 connection is sent a golden reply without its events, a version 8 one with" do
    server = jsonl(@server_fixtures)

    for frame <- server,
        type = frame["type"],
        type in ~w(text_done row history_page),
        payload = Map.delete(frame, "type"),
        golden_event_blocks([frame]) != [] do
      old = ReplyBlocks.for_session(type, payload, :companion, 7, [])
      assert golden_event_blocks([Map.put(old, "type", type)]) == []
      assert :ok = Protocol.validate_server_payload(type, old)
      assert ReplyBlocks.for_session(type, payload, :companion, 8, []) == payload
    end
  end

  # M89 §06: version 8 carries `trips`, the lists' block for the owner's
  # trips, a kept kind: ids and the title, the rows the turn added or changed,
  # none for a trip it only read. Goldens of both, each the builder's own.
  test "a reply's trips are version 8's kept block, with goldens of a change and a read", %{
    schema: schema,
    protocol: protocol
  } do
    defs = schema["$defs"]
    assert defs["tripsBlock"]["x-since-versions"] == %{"companion" => 8, "mobile" => 3}
    assert defs["tripsBlock"]["properties"]["trips"]["maxItems"] == ReplyBlocks.max_trips()
    assert "trips" in defs["replyBlock"]["properties"]["type"]["enum"]

    blocks = golden_blocks(jsonl(@server_fixtures), "trips")
    trips = Enum.flat_map(blocks, & &1["trips"])

    for block <- blocks do
      touches =
        for trip <- block["trips"],
            do: {:trip, %{trip_id: trip["trip_id"], title: trip["title"], rows: trip["rows"]}}

      assert ReplyBlocks.trips(touches) == [block]
    end

    assert Enum.any?(trips, &(&1["rows"] != []))
    assert Enum.any?(trips, &(&1["rows"] == []))

    [_before, blocks_section] = String.split(protocol, "## Blocks under a reply", parts: 2)
    assert blocks_section =~ "**Trips, by id** (version 8)"
    assert blocks_section =~ "(`checklists`, the owner's lists, and `trips`, the owner's trips)"
  end

  test "a version 7 connection is sent a golden reply without its trips, a version 8 one with" do
    for frame <- jsonl(@server_fixtures),
        type = frame["type"],
        type in ~w(text_done row history_page),
        payload = Map.delete(frame, "type"),
        golden_blocks([frame], "trips") != [] do
      old = ReplyBlocks.for_session(type, payload, :companion, 7, [])
      assert golden_blocks([Map.put(old, "type", type)], "trips") == []
      assert :ok = Protocol.validate_server_payload(type, old)
      assert ReplyBlocks.for_session(type, payload, :companion, 8, []) == payload
    end
  end

  test "the codec takes a trips block beside the others, and refuses one the export rules out" do
    done = %{"turn_id" => "t-1", "server_seq" => 7, "text" => "Planned."}
    trip = %{"trip_id" => "tr_4q8m2x7v1d", "title" => "Varonne", "rows" => ["ti_7h2k9m4p1c"]}
    trips = %{"type" => "trips", "trips" => [trip]}
    list = %{"list_id" => "ck_3m9q2x7d1a", "title" => "Fermix", "rows" => []}
    checklists = %{"type" => "checklists", "lists" => [list]}

    assert :ok =
             Protocol.validate_server_payload(
               "text_done",
               Map.put(done, "blocks", [checklists, trips])
             )

    for blocks <- [
          [trips, trips],
          [%{trips | "trips" => []}],
          [%{trips | "trips" => List.duplicate(trip, ReplyBlocks.max_trips() + 1)}],
          [%{trips | "trips" => [%{trip | "rows" => ["Fish market"]}]}],
          [%{trips | "trips" => [%{trip | "trip_id" => "ck_3m9q2x7d1a"}]}],
          [%{trips | "trips" => [Map.delete(trip, "title")]}]
        ] do
      assert {:error, {:invalid_field, "blocks"}} =
               Protocol.validate_server_payload("text_done", Map.put(done, "blocks", blocks)),
             "text_done accepted blocks #{inspect(blocks)}"
    end
  end

  # M85 §07: a reply's lists ride beside its places, by id, on every version.
  test "the codec takes a checklists block beside places, and refuses one the export rules out" do
    done = %{"turn_id" => "t-1", "server_seq" => 7, "text" => "Filed both."}
    list = %{"list_id" => "ck_3m9q2x7d1a", "title" => "Fermix", "rows" => ["ci_7k2m9d0q4a"]}
    checklists = %{"type" => "checklists", "lists" => [list]}

    assert :ok =
             Protocol.validate_server_payload("text_done", Map.put(done, "blocks", [checklists]))

    for blocks <- [
          [checklists, checklists],
          [%{checklists | "lists" => []}],
          [%{checklists | "lists" => List.duplicate(list, ReplyBlocks.max_checklists() + 1)}],
          [%{checklists | "lists" => [%{list | "rows" => ["Lemons"]}]}],
          [%{checklists | "lists" => [Map.delete(list, "title")]}]
        ] do
      assert {:error, {:invalid_field, "blocks"}} =
               Protocol.validate_server_payload("text_done", Map.put(done, "blocks", blocks)),
             "text_done accepted blocks #{inspect(blocks)}"
    end
  end

  test "the codec refuses blocks the export rules out" do
    place = %{"name" => "Example Coffee", "location" => %{"latitude" => 1, "longitude" => 2}}
    places = %{"type" => "places", "places" => [place]}
    done = %{"turn_id" => "t", "server_seq" => 1, "text" => "x"}

    assert :ok = Protocol.validate_server_payload("text_done", Map.put(done, "blocks", [places]))

    for blocks <- [
          [],
          [places, places],
          [%{"type" => "events", "events" => [place]}],
          [%{places | "places" => []}],
          [%{places | "places" => List.duplicate(place, ReplyBlocks.max_places() + 1)}],
          %{"type" => "places"}
        ] do
      for type <- ~w(text_done row) do
        payload =
          if type == "row",
            do: row_payload() |> Map.put("blocks", blocks),
            else: Map.put(done, "blocks", blocks)

        assert {:error, {:invalid_field, "blocks"}} =
                 Protocol.validate_server_payload(type, payload),
               "#{type} accepted blocks #{inspect(blocks)}"
      end
    end
  end

  # Two block types are sent by name: only to a session whose hello named
  # them, on this socket from version 8 (`client_hello.draws`) and on the
  # phone's from protocol 3 (`caps.phone.draws`), so they carry a marker
  # naming each wire's field in place of `x-since-versions`. The hello's
  # field is additive and optional, as the phone's is, and moves no version.
  test "choices and email_drafts are sent by name, from version 8, to a hello that named them",
       %{schema: schema, protocol: protocol} do
    defs = schema["$defs"]
    named = ["choices", "email_drafts"]

    for def <- ~w(choicesBlock emailDraftsBlock) do
      assert defs[def]["x-sent-when-named"] ==
               %{"companion" => "client_hello.draws", "mobile" => "hello.caps.phone.draws"}

      refute Map.has_key?(defs[def], "x-since-versions")
    end

    assert defs["choicesBlock"]["properties"]["choices"]["minItems"] == 2
    assert defs["choicesBlock"]["properties"]["choices"]["maxItems"] == ReplyBlocks.max_choices()

    assert defs["emailDraftsBlock"]["properties"]["drafts"]["maxItems"] ==
             ReplyBlocks.max_drafts()

    draws = defs["client_hello"]["properties"]["draws"]
    assert draws["maxItems"] == ReplyBlocks.max_hello_draws()
    assert draws["items"]["pattern"] == "^[a-z][a-z0-9_]{0,31}$"
    refute "draws" in defs["client_hello"]["required"]

    assert ReplyBlocks.sent_types(:companion, 8, named) == ReplyBlocks.types()
    assert ReplyBlocks.sent_types(:companion, 8, []) == ~w(places checklists events trips)
    assert ReplyBlocks.sent_types(:companion, 7, named) == ~w(places checklists)

    refute protocol =~ "never on this socket"

    assert protocol =~
             "| `client_hello` | `protocol_version` (int > 0); `primary_epoch?` " <>
               "(int > 0); `draws?` (block types) |"

    [_before, section] = String.split(protocol, "## Blocks under a reply", parts: 2)
    assert section =~ "sent by name"
    assert section =~ "`client_hello.draws`"
    assert section =~ "needs no version"
  end

  # The golden hello names both types sent by name, and the goldens carry a
  # reply with each block as a connection whose hello named them is sent it,
  # each the builder's own: the chips under a question, and a draft under
  # its sentence alone. The row the engine stores ends with the draft's
  # words, so a connection that named none, and one on version 7, is sent
  # that whole text and neither block.
  test "a connection that named the types sent by name is sent the goldens, every other the whole",
       %{schema: schema} do
    [hello] = @client_fixtures |> jsonl() |> Enum.filter(&Map.has_key?(&1, "draws"))
    assert hello == %{"type" => "client_hello", "protocol_version" => 8, "draws" => named_types()}
    named = ReplyBlocks.named_types(ReplyBlocks.hello_draws(hello["draws"]))
    assert named == named_types()

    goldens =
      for %{"type" => "text_done"} = frame <- jsonl(@server_fixtures),
          named_blocks(frame) != [],
          do: Map.delete(frame, "type")

    assert [[%{"type" => "choices"}], [%{"type" => "email_drafts"}], [unsent]] =
             Enum.map(goldens, &named_blocks/1)

    # A draft made with no mail plugin connected and no recipient known yet.
    assert [%{"draft_id" => _id} = draft] = unsent["drafts"]
    refute Map.has_key?(draft, "from")
    refute Map.has_key?(draft, "to")

    for golden <- goldens do
      stored = stored_reply(golden)
      assert ReplyBlocks.build(stored["text"], built_from(golden["blocks"])) == golden["blocks"]
      assert ReplyBlocks.for_session("text_done", stored, :companion, 8, named) == golden
      assert schema_errors(Map.put(golden, "type", "text_done"), ref("serverEvent"), schema) == []

      for {version, named} <- [{8, []}, {7, named}] do
        sent = ReplyBlocks.for_session("text_done", stored, :companion, version, named)
        assert sent == Map.delete(stored, "blocks"), "version #{version} #{inspect(named)}"
        assert :ok = Protocol.validate_server_payload("text_done", sent)
      end
    end
  end

  defp named_types, do: ["choices", "email_drafts"]

  defp named_blocks(frame),
    do: Enum.filter(Map.get(frame, "blocks", []), &(&1["type"] in named_types()))

  # The reply as the engine stores it: the sentence, then each draft's words.
  defp stored_reply(%{"blocks" => [%{"type" => "email_drafts", "drafts" => drafts}]} = golden),
    do: %{golden | "text" => ReplyBlocks.stored_text(golden["text"], drafts)}

  defp stored_reply(golden), do: golden

  # The holder's records a golden block is built from.
  defp built_from(blocks) do
    Enum.map(blocks, fn
      %{"type" => "choices", "choices" => chips} -> {:choices, chips}
      %{"type" => "email_drafts", "drafts" => drafts} -> {:email_drafts, drafts}
    end)
  end

  # The codec's block check is the one both wires share: it takes each block
  # the export describes, and refuses each field outside its bounds, one by
  # one, as the schema does wherever a schema can say it.
  test "the codec takes choices and email_drafts, and refuses each field the export rules out",
       %{schema: schema} do
    done = %{"turn_id" => "t-1", "server_seq" => 7, "text" => ""}
    choices = %{"type" => "choices", "choices" => ["Book Thursday", "Friday instead", "Not now"]}
    drafts = %{"type" => "email_drafts", "drafts" => [golden_draft()]}

    for blocks <- taken_named_blocks(choices, drafts) do
      assert :ok = Protocol.validate_server_payload("text_done", Map.put(done, "blocks", blocks)),
             inspect(blocks)

      for block <- blocks, do: assert(block_errors(block, schema) == [], inspect(block))
    end

    refused =
      Enum.map(refused_choices(), &{%{choices | "choices" => &1.value}, &1.schema?}) ++
        Enum.map(refused_drafts(), &{%{drafts | "drafts" => &1.value}, &1.schema?})

    for {block, schema?} <- refused do
      assert {:error, {:invalid_field, "blocks"}} =
               Protocol.validate_server_payload("text_done", Map.put(done, "blocks", [block])),
             "codec took #{inspect(block)}"

      refused_by_schema? = block_errors(block, schema) != []
      assert refused_by_schema? == schema?, "schema on #{inspect(block)}"
    end

    assert {:error, {:invalid_field, "blocks"}} =
             Protocol.validate_server_payload(
               "text_done",
               Map.put(done, "blocks", [drafts, drafts])
             )
  end

  # A mailbox is needed only to send a mail and a recipient only once it is
  # known, so a draft's from and to are absent keys, never nulls, on both
  # wires: each export requires neither, says when each is absent and what a
  # client that reads a draft's fields whole does, and so do both protocols.
  test "a draft has its mailbox and its recipients only when it has them", %{schema: schema} do
    mobile = @mobile_schema_path |> File.read!() |> Jason.decode!()
    phone_protocol = @mobile_protocol_path |> File.read!() |> String.replace(~r/\s+/, " ")
    protocol = @protocol_path |> File.read!() |> String.replace(~r/\s+/, " ")

    for root <- [schema, mobile] do
      draft = root["$defs"]["emailDraft"]
      assert draft["required"] == ~w(draft_id subject body text)
      assert draft["description"] =~ "from is absent when the draft was made with no mail plugin"
      assert draft["description"] =~ "to is absent while the draft names no recipient"
      assert draft["description"] =~ ~s(draws such a draft from its text under the word "Email")
    end

    assert phone_protocol =~ "`from?`"
    assert phone_protocol =~ "| `to?` |"
    assert phone_protocol =~ ~s(from its `text` under the word "Email", and refuses nothing)
    [_before, section] = String.split(protocol, "## Blocks under a reply", parts: 2)
    assert section =~ "no `from` when it was made with no mail plugin connected"
  end

  # A draft's words are what a reader that draws no card reads, and what a
  # card whose fields a client cannot read is drawn from; Copy on a card
  # takes the body, or the words where the card is drawn from them. And the
  # contract says only what the engine knows: a draft with no mailbox is one
  # the owner copies, never one Fermix cannot send.
  test "a draft's words are what a card with no fields is drawn from, and Copy takes the body",
       %{schema: schema} do
    mobile = @mobile_schema_path |> File.read!() |> Jason.decode!()
    phone_protocol = @mobile_protocol_path |> File.read!() |> String.replace(~r/\s+/, " ")
    protocol = @protocol_path |> File.read!() |> String.replace(~r/\s+/, " ")
    copy = "Copy on a card takes the body, or these words where the card is drawn from them"

    for root <- [schema, mobile] do
      description = root["$defs"]["emailDraft"]["description"]

      assert description =~
               "what a card whose fields a client cannot read is drawn from; " <> copy

      refute description =~ "what Copy on a card copies"
      refute description =~ "cannot send"
    end

    [_before, row] = String.split(phone_protocol, "| `text` | The engine's words", parts: 2)
    assert row =~ "what a card whose fields a phone cannot read is drawn from; " <> copy
    refute phone_protocol =~ "what Copy on a card copies"

    for text <- [phone_protocol, protocol], do: refute(text =~ "Fermix cannot send")
  end

  # A draft's mailbox name and its words are bounded in the export as the
  # codec bounds them: the name one line, as a subject is; the words plain
  # text, as a body is, at most the bytes the tool's words can reach.
  test "a draft's mailbox name and words carry the codec's bounds", %{schema: schema} do
    draft = schema["$defs"]["emailDraft"]["properties"]
    name = draft["from"]["properties"]["name"]

    assert name["minLength"] == 1
    assert name["x-max-bytes"] == ReplyBlocks.max_mailbox_name_bytes()
    assert name["pattern"] == draft["subject"]["pattern"]
    assert draft["text"]["x-max-bytes"] == ReplyBlocks.max_draft_text_bytes()
    assert draft["text"]["pattern"] == draft["body"]["pattern"]
  end

  # An address is where the mail goes, so a character that hides or turns
  # what a card shows (a direction mark, a zero-width space, a tag character:
  # category Cf, which `ReplyBlocks.unseen?/1` refuses) is refused in every
  # address of a draft, by the codec and the export alike. A subject, a body
  # and a text are prose, where such a character is ordinary (a zero-width
  # non-joiner in Persian), so they keep it.
  test "an address refuses a format character, a subject and a body keep it", %{schema: schema} do
    done = %{"turn_id" => "t-1", "server_seq" => 7, "text" => ""}
    draft = golden_draft()
    block = &%{"type" => "email_drafts", "drafts" => [&1]}

    for address <- hidden_addresses(),
        field <- ~w(to cc bcc from) do
      refused =
        if field == "from",
          do: put_in(draft, ["from", "address"], address),
          else: %{draft | field => [address]}

      assert {:error, {:invalid_field, "blocks"}} =
               Protocol.validate_server_payload(
                 "text_done",
                 Map.put(done, "blocks", [block.(refused)])
               ),
             "codec took #{inspect(address)} in #{field}"

      assert block_errors(block.(refused), schema) != [],
             "schema took #{inspect(address)} in #{field}"
    end

    for mark <- ["\u{202E}", "\u{200B}", "\u{E0041}", "\u{200C}"] do
      kept = %{
        draft
        | "subject" => "Lunch#{mark} on Thursday",
          "body" => "Hi Anna,#{mark}\nThursday?",
          "text" => "Email draft#{mark}, not sent"
      }

      assert :ok =
               Protocol.validate_server_payload(
                 "text_done",
                 Map.put(done, "blocks", [block.(kept)])
               ),
             inspect(mark)

      assert block_errors(block.(kept), schema) == [], inspect(mark)
    end
  end

  # One address per format character the rule names, in the local part, the
  # domain and at the end.
  defp hidden_addresses,
    do: ["anna\u{202E}@example.com", "anna@exa\u{200B}mple.com", "anna@example.com\u{E0041}"]

  defp block_errors(block, schema),
    do: WireSchema.errors(block, WireSchema.ref("replyBlock"), schema)

  # One rule for a character the owner cannot see (`ReplyBlocks.unseen?/1`):
  # each character below, inside a chip and inside an address's local part
  # and its domain, is refused or taken alike by the codec and by both
  # wires' schemas, as the rule says of it.
  test "a character the owner cannot see is one rule in the codec and both schemas", %{
    schema: schema
  } do
    mobile = @mobile_schema_path |> File.read!() |> Jason.decode!()

    for {char, unseen?} <- unseen_table() do
      assert ReplyBlocks.unseen?(char) == unseen?, inspect(char)
      chips = %{"type" => "choices", "choices" => ["Not now", "Yes" <> char <> "x"]}

      drafts =
        for address <- ["an" <> char <> "na@example.com", "anna@exa" <> char <> "mple.com"],
            do: %{"type" => "email_drafts", "drafts" => [%{golden_draft() | "to" => [address]}]}

      for block <- [chips | drafts] do
        assert codec_takes?(block) == not unseen?, "codec on #{inspect(block)}"

        for root <- [schema, mobile],
            do: assert(block_errors(block, root) == [] == not unseen?, inspect(block))
      end
    end

    # The phone's PROTOCOL.md states the rule once, for chips and addresses,
    # and the schemas say what their pattern cannot: a card's answers.
    phone_protocol = @mobile_protocol_path |> File.read!() |> String.replace(~r/\s+/, " ")
    named = "U+3164, U+FE00–U+FE0F, U+FFA0, U+FFF0–U+FFF8 and U+E0000–U+E0FFF"
    assert length(String.split(phone_protocol, named)) == 2

    for root <- [schema, mobile] do
      choices = root["$defs"]["choicesBlock"]["description"]
      assert choices =~ String.replace(named, "\u{2013}", "-")
      assert choices =~ "Approve, Deny or Always allow"

      assert root["$defs"]["emailAddress"]["description"] =~
               String.replace(named, "\u{2013}", "-")
    end
  end

  defp codec_takes?(block) do
    done = %{"turn_id" => "t-1", "server_seq" => 7, "text" => "", "blocks" => [block]}
    Protocol.validate_server_payload("text_done", done) == :ok
  end

  # Each character and whether the owner cannot see it: every category the
  # rule names and every named range at both ends, then visible ones beside
  # them, a joining mark, and code points Unicode has not assigned.
  defp unseen_table do
    unseen =
      ~w(0009 0085 00A0 00AD 034F 115F 1160 17B4 17B5 180B 180E 180F 200B 202E 2028 2065
         2800 3000 3164 E000 F8FF FE00 FE0F FEFF FFA0 FFF0 FFF8 E0000 E0041 E0080 E0100
         E01EF E0FFF F0000 10FFFD)

    seen =
      ~w(00ED 0301 034E 0378 0947 115E 1161 17B3 17B6 180A 2764 2801 306F 3165 FFA1 FFEF
         E1000 1F44D)

    Enum.map(unseen, &{code_point(&1), true}) ++ Enum.map(seen, &{code_point(&1), false})
  end

  defp code_point(hex), do: <<String.to_integer(hex, 16)::utf8>>

  defp golden_draft do
    %{
      "draft_id" => "dr_0a1b2c3d4e",
      "from" => %{"plugin" => "gmail", "name" => "Gmail", "address" => "me@example.com"},
      "to" => ["anna@example.com"],
      "cc" => ["bob@example.com"],
      "bcc" => ["carol@example.com"],
      "subject" => "Lunch on Thursday",
      "body" => "Hi Anna,\n\tThursday at 12:30?\n\nSam",
      "text" => "Email from me@example.com to anna@example.com: Lunch on Thursday"
    }
  end

  defp taken_named_blocks(choices, drafts) do
    draft = golden_draft()
    twenty = for n <- 1..20, do: "guest#{n}@example.com"
    long_address = String.duplicate("a", 254 - byte_size("@example.com")) <> "@example.com"

    [
      [choices, drafts],
      [%{choices | "choices" => ["Yes", "No"]}],
      [%{choices | "choices" => ["Café à 8 h", "Ça marche", "Pas ce soir"]}],
      [%{choices | "choices" => [String.duplicate("é", 32), "No"]}],
      [%{choices | "choices" => [String.duplicate("😀", 32), "No"]}],
      [%{choices | "choices" => ["Book it: 12:30", "Send it (now)"]}],
      [
        %{
          drafts
          | "drafts" => [
              Map.drop(draft, ~w(cc bcc)),
              put_in(draft, ["from"], %{"plugin" => "agentmail", "name" => "AgentMail"}),
              %{draft | "to" => twenty, "cc" => twenty, "bcc" => [long_address]}
            ]
        }
      ],
      [
        %{
          drafts
          | "drafts" => [
              Map.delete(draft, "from"),
              Map.delete(draft, "to"),
              Map.drop(draft, ~w(from to cc bcc))
            ]
        }
      ],
      [
        %{
          drafts
          | "drafts" => [
              %{
                draft
                | "to" => [
                    "jos\u{00E9}@m\u{00FC}ller.example",
                    "\u{7528}\u{6237}@\u{4F8B}\u{5B50}.\u{4E2D}\u{56FD}"
                  ]
              }
            ]
        }
      ],
      [
        %{
          drafts
          | "drafts" => [
              %{
                draft
                | "subject" => String.duplicate("é", 125),
                  "body" => String.duplicate("a", 16_384)
              }
            ]
        }
      ],
      [
        %{
          drafts
          | "drafts" => [
              %{
                draft
                | "from" => %{"plugin" => "gmail", "name" => String.duplicate("é", 32)},
                  "text" => "Email draft\n\t" <> String.duplicate("a", 32_768 - 13)
              }
            ]
        }
      ]
    ]
  end

  # Each chip list the codec refuses; `schema?` is false where a schema
  # cannot say the rule (no two equal, ignoring case).
  defp refused_choices do
    plain = [
      ["Yes"],
      ["Yes", "No", "Maybe", "Later"],
      ["Yes", ""],
      ["Yes", String.duplicate("a", 33)],
      ["Yes", " No"],
      ["Yes", "No "],
      ["Yes", "No\u00A0thanks"],
      ["Yes", "No\u3000thanks"],
      ["Yes", "No\tthanks"],
      ["Yes", "No\nthanks"],
      ["Yes", "No\u0085thanks"],
      ["Yes", "No\u200Bthanks"],
      ["Yes", "No\u200Dthanks"],
      ["Yes", "\u202ENo"],
      ["Yes", "No\u2028thanks"],
      ["Yes", "No\u2029thanks"],
      ["Yes", "See http://example.com"],
      ["Yes", "ftp://x"],
      ["Yes", "WWW.Example"],
      ["Yes", "go to www.x"],
      ["Yes", "/new"],
      ["Yes", 7],
      "Yes"
    ]

    marks = for mark <- ~w(* _ ` ~ [ ] < > | #), do: ["Yes", "No #{mark} thanks"]

    unseen = [
      ["Book it" <> String.duplicate("\u{E0100}", 25), "Not now"],
      ["Love it \u{2764}\u{FE0F}", "Not now"]
    ]

    # An approval card's answer, which the schema's description names.
    card_answers =
      for answer <- ["Approve", "deny", "Always Allow"],
          do: %{value: ["Not now", answer], schema?: false}

    Enum.map(plain ++ marks ++ unseen, &%{value: &1, schema?: true}) ++
      [%{value: ["Yes", "yes"], schema?: false}, %{value: ["Not now", "NOT NOW"], schema?: false}] ++
      card_answers
  end

  defp refused_drafts do
    draft = golden_draft()
    twenty_one = for n <- 1..21, do: "guest#{n}@example.com"
    over = String.duplicate("a", 255 - byte_size("@example.com")) <> "@example.com"

    bad_addresses =
      [
        "Anna <anna@example.com>",
        "anna@example.com ",
        "anna smith@example.com",
        "anna@ex,ample.com"
      ] ++
        [
          "anna;b@example.com",
          "\"anna\"@example.com",
          "anna@example.com\n",
          "anna@exam\u00A0ple.com"
        ] ++
        ["annaexample.com", "anna@b@example.com", "@example.com", "anna@", over, ""]

    drafts =
      [[], List.duplicate(draft, 4), [Map.put(draft, "cc", [])], [Map.put(draft, "bcc", [])]] ++
        Enum.map(~w(draft_id subject body text), &[Map.delete(draft, &1)]) ++
        [[%{draft | "from" => nil}], [%{draft | "to" => nil}]] ++
        Enum.map(
          ["dr_0a1b2c3d4", "DR_0a1b2c3d4e", "dr_0A1B2C3D4E", "dr_0a1b2c3d4e5"],
          &[%{draft | "draft_id" => &1}]
        ) ++
        Enum.map(
          [
            "gmail",
            %{"plugin" => "Gmail", "name" => "Gmail"},
            %{"plugin" => "gmail", "name" => ""},
            %{"plugin" => "gmail"},
            %{"name" => "Gmail"},
            %{"plugin" => "gmail", "name" => "Gmail", "address" => "me"}
          ] ++ Enum.map(refused_mailbox_names(), &%{"plugin" => "gmail", "name" => &1}),
          &[%{draft | "from" => &1}]
        ) ++
        Enum.map(bad_addresses, &[%{draft | "to" => [&1]}]) ++
        [
          [%{draft | "to" => []}],
          [%{draft | "to" => twenty_one}],
          [%{draft | "to" => "anna@example.com"}]
        ] ++
        [[%{draft | "cc" => twenty_one}], [%{draft | "bcc" => ["Anna <anna@example.com>"]}]] ++
        Enum.map(
          [
            "",
            String.duplicate("a", 251),
            "Lunch\nThursday",
            "Lunch\tThursday",
            "Lunch\u2028Thursday",
            "Lunch\u2029"
          ],
          &[%{draft | "subject" => &1}]
        ) ++
        Enum.map(
          ["", String.duplicate("a", 16_385), "Hi\rAnna", "Hi\u0000", "Hi\u0085Anna", "Hi\u007F"],
          &[%{draft | "body" => &1}]
        ) ++
        Enum.map(
          ["", 7, String.duplicate("a", 32_769), "Email\rdraft", "Email\u0000", "Email\u0085"],
          &[%{draft | "text" => &1}]
        ) ++
        [[%{draft | "text" => "Email\u007F"}]]

    Enum.map(drafts, &%{value: &1, schema?: true})
  end

  # A mailbox name is one line of 1 to 64 bytes.
  defp refused_mailbox_names do
    [
      String.duplicate("a", 65),
      String.duplicate("é", 32) <> "a",
      "Gm\nail",
      "Gmail\r",
      "Gm\u0000ail",
      "Gm\u0085ail",
      "Gmail\u2028",
      "Gm\u2029ail"
    ]
  end

  # M56 §4.2: the call's one row when it ends, as the Mac hears it and as a
  # history page carries it: with its gist, and with its task list when the
  # gist could not be made.
  test "golden ended rows carry a call's gist or its task list, as row and history", %{
    protocol: protocol
  } do
    server = jsonl(@server_fixtures)
    ended? = &(get_in(&1, ["metadata", "call", "event"]) == "ended")

    assert %{"type" => "row", "kind" => "text", "metadata" => %{"call" => call}} =
             row = Enum.find(server, ended?)

    assert :ok = Protocol.validate_call_metadata(call)
    assert call["gist_status"] == "written"
    assert [sentence, _gist] = String.split(row["text"], "\n\n")
    assert sentence == "Voice call, 6 minutes"

    paged =
      server
      |> Enum.filter(&(&1["type"] == "history_page"))
      |> Enum.flat_map(& &1["messages"])
      |> Enum.find(ended?)

    assert %{"role" => "assistant", "kind" => "text", "media_refs" => []} = paged
    assert :ok = Protocol.validate_call_metadata(paged["metadata"]["call"])
    assert paged["metadata"]["call"]["gist_status"] == "failed"
    assert paged["content"] =~ ~r/\AVoice call, 2 minutes\n\n- Completed: /

    [_before, calls] = String.split(protocol, "### A Live call's rows", parts: 2)

    for key <- ~w(engine gist_status) do
      assert calls =~ "| `#{key}` |", "PROTOCOL.md has no row for call.#{key}"
    end
  end

  # M56 §4.6, §6: a version 2 cancel may stop a task that outlived its call,
  # named by its three ids; its acknowledgement is that task's done row.
  test "cancel publishes task_ref as a version 2 field, with a golden and its rows", %{
    schema: schema,
    protocol: protocol
  } do
    task_ref = schema["$defs"]["cancel"]["properties"]["task_ref"]

    assert task_ref["type"] == "object"
    assert task_ref["x-since-version"] == 2
    assert Enum.sort(task_ref["required"]) == ~w(call_uuid revision task_id)
    refute "task_ref" in schema["$defs"]["cancel"]["required"]

    golden =
      @client_fixtures
      |> jsonl()
      |> Enum.find(&(&1["type"] == "cancel" and Map.has_key?(&1, "task_ref")))

    assert %{"task_ref" => %{"call_uuid" => _uuid, "task_id" => _id, "revision" => _rev}} =
             golden

    server = jsonl(@server_fixtures)

    for event <- ~w(task_running task_done) do
      row = Enum.find(server, &(get_in(&1, ["metadata", "call", "event"]) == event))
      assert %{"type" => "row", "kind" => "text"} = row, "no golden #{event} row"
      assert :ok = Protocol.validate_call_metadata(row["metadata"]["call"])
    end

    [_before, calls] = String.split(protocol, "### A Live call's rows", parts: 2)
    assert calls =~ "`task_running`"
    assert calls =~ "`task_done`"
    assert protocol =~ "`task_ref`"
  end

  test "the golden fixtures cover every event of the catalog by direction" do
    assert fixture_types(@client_fixtures) == MapSet.new(Protocol.client_events())
    assert fixture_types(@server_fixtures) == MapSet.new(Protocol.server_events())
  end

  test "the golden fixtures carry both history cursors and a search page" do
    client = jsonl(@client_fixtures)
    server = jsonl(@server_fixtures)

    assert Enum.any?(client, &(&1["type"] == "history_pull" and Map.has_key?(&1, "after_seq")))
    assert Enum.any?(client, &(&1["type"] == "history_pull" and Map.has_key?(&1, "before_seq")))
    assert Enum.any?(client, &(&1["type"] == "history_search" and Map.has_key?(&1, "before_seq")))
    assert Enum.any?(server, &Map.has_key?(&1, "next_before_seq"))
    assert Enum.any?(server, &(&1["type"] == "search_results" and &1["hits"] != []))
    assert Enum.any?(server, &(&1["reason"] == "unsupported_protocol_version"))
  end

  test "the golden server_hello advertises the module's live window" do
    {min, max} = Protocol.supported_version_range()
    hellos = @server_fixtures |> jsonl() |> Enum.filter(&(&1["type"] == "server_hello"))

    for hello <- hellos do
      assert Map.drop(hello, ~w(primary_epoch role commands attachments protocol_version)) ==
               %{"type" => "server_hello", "min_version" => min, "max_version" => max}
    end

    # M97 §3.4: a hello that served a newer client its newest names it.
    assert [%{"protocol_version" => ^max}] =
             Enum.filter(hellos, &Map.has_key?(&1, "protocol_version"))

    assert [%{"min_protocol_version" => served}] =
             @client_fixtures |> jsonl() |> Enum.filter(&Map.has_key?(&1, "min_protocol_version"))

    assert served <= max
  end

  # M75 D14: both hellos carry the primary epoch, optional on each, with a
  # golden of each and of the refusal of a client that has seen a higher one.
  test "the schema and the goldens carry the primary epoch on both hellos", %{
    schema: schema,
    protocol: protocol
  } do
    defs = schema["$defs"]
    epoch = %{"type" => "integer", "minimum" => 1, "maximum" => 18_446_744_073_709_551_615}

    for def <- ~w(client_hello server_hello) do
      assert Map.take(defs[def]["properties"]["primary_epoch"], ~w(type minimum maximum)) ==
               epoch,
             def

      refute "primary_epoch" in defs[def]["required"], def
    end

    client = jsonl(@client_fixtures)
    server = jsonl(@server_fixtures)
    assert Enum.any?(client, &(&1["type"] == "client_hello" and &1["primary_epoch"] > 0))
    assert Enum.any?(server, &(&1["type"] == "server_hello" and &1["primary_epoch"] > 0))

    stale = Enum.find(server, &(&1["reason"] == "stale_primary"))
    assert stale["message"] =~ ~r/^This engine is at epoch \d+; you have seen epoch \d+: /

    [_before, versioning] = String.split(protocol, "## Handshake state machine", parts: 2)
    [handshake, _after] = String.split(versioning, "## Rollout", parts: 2)
    assert handshake =~ "### Primary epoch"
    assert handshake =~ "keeps the highest"
    assert handshake =~ "`error: stale_primary`"
  end

  # M75: `server_hello.role` tells a desktop app whether the engine is the
  # primary, whose epoch it compares, or a device-role engine, whose it never
  # does; optional in the schema, since an older daemon sends none.
  test "server_hello names the engine's role, and the documentation the client rule", %{
    schema: schema,
    protocol: protocol
  } do
    server_hello = schema["$defs"]["server_hello"]
    assert server_hello["properties"]["role"]["enum"] == ~w(primary device)
    refute "role" in server_hello["required"]

    hello = @server_fixtures |> jsonl() |> Enum.find(&(&1["type"] == "server_hello"))
    assert hello["role"] in ~w(primary device)
    assert schema_errors(Map.delete(hello, "role"), ref("serverEvent"), schema) == []
    refute schema_errors(Map.put(hello, "role", "owner"), ref("serverEvent"), schema) == []

    [_before, epoch] = String.split(protocol, "### Primary epoch", parts: 2)
    [epoch, _after] = String.split(epoch, "## Rollout", parts: 2)
    assert epoch =~ "`role`"
    assert epoch =~ "from a `primary` only"
    assert epoch =~ "treated as `primary`"
  end

  test "every golden client frame decodes against the live protocol" do
    for line <- fixture_lines(@client_fixtures) do
      assert {:ok, %{type: type, payload: payload}} = Protocol.decode_client_event(line),
             "golden client frame did not decode: #{line}"

      assert Map.put(payload, "type", type) == Jason.decode!(line)
    end
  end

  test "every golden server frame is reproduced exactly by the encoder" do
    for frame <- jsonl(@server_fixtures) do
      assert {:ok, line} =
               Protocol.encode_server_event(frame["type"], Map.delete(frame, "type")),
             "encoder refused golden server frame: #{inspect(frame)}"

      assert String.ends_with?(line, "\n")
      assert Jason.decode!(line) == frame
    end
  end

  test "every golden fixture validates against the exported schema", %{schema: schema} do
    for frame <- jsonl(@client_fixtures) do
      assert schema_errors(frame, ref("clientEvent"), schema) == [], "client #{frame["type"]}"
    end

    for frame <- jsonl(@server_fixtures) do
      assert schema_errors(frame, ref("serverEvent"), schema) == [], "server #{frame["type"]}"
    end
  end

  # A gate that accepts everything proves nothing, so the drift the schema is
  # there to catch is exercised directly.
  test "the schema refuses frames that drift from the exported shape", %{schema: schema} do
    store_row = %{"server_seq" => 1, "role" => "assistant", "content" => "hi"}

    page = %{
      "type" => "history_page",
      "profile_id" => "main",
      "messages" => [store_row],
      "history_head_seq" => 1
    }

    refute schema_errors(page, ref("serverEvent"), schema) == []

    both = %{
      "type" => "history_pull",
      "profile_id" => "main",
      "after_seq" => 0,
      "before_seq" => 4,
      "limit" => 10
    }

    refute schema_errors(both, ref("clientEvent"), schema) == []

    attached = %{
      "type" => "attach_file",
      "attach_id" => "../photo",
      "kind" => "image",
      "mime" => "image/jpeg",
      "size_bytes" => 12,
      "sha256" => String.duplicate("a", 64)
    }

    refute schema_errors(attached, ref("clientEvent"), schema) == []

    refute schema_errors(
             %{attached | "attach_id" => "photo", "kind" => "picture"},
             ref("clientEvent"),
             schema
           ) == []

    offered = %{
      "type" => "server_hello",
      "min_version" => 6,
      "max_version" => 7,
      "attachments" => %{"dir" => "companion/inbox", "max_bytes" => 1}
    }

    refute schema_errors(offered, ref("serverEvent"), schema) == []
    refute schema_errors(%{"type" => "ping"}, ref("clientEvent"), schema) == []
  end

  test "no exported field accepts an explicit null", %{schema: schema, protocol: protocol} do
    assert null_typed_paths(schema, "#") == []
    assert protocol =~ "never an explicit `null`"
  end

  test "documentation records the transport and the handshake", %{protocol: protocol} do
    assert protocol =~ "companion.sock"
    assert protocol =~ "`0600`"
    assert protocol =~ "65,536 bytes"
    assert protocol =~ "`min_version` the oldest still"
    assert protocol =~ "handshake_required"
    assert protocol =~ "unexpected_client_hello"
    assert protocol =~ "Unicode scalar values"

    for type <- Protocol.client_events() ++ Protocol.server_events() do
      assert protocol =~ "| `#{type}` |", "PROTOCOL.md has no table row for #{type}"
    end
  end

  # approval_resolved reaches only the connections open when a card ends, so
  # a client that was away learns of it only by the card not coming back.
  test "documentation tells a client to drop the cards not sent after server_hello", %{
    protocol: protocol
  } do
    [_before, approvals] = String.split(protocol, "## Approvals", parts: 2)
    assert approvals =~ "When `server_hello` arrives, a client drops every card it shows"
  end

  # M106 §8, D12 (stage S6): an approval card is no longer only a turn's on
  # this socket: one asked in the app with no turn goes here too. No field
  # and no version moved; the schema's own words say what is true now.
  test "the schema's approval says a card may be asked in the app with no turn" do
    description =
      (@schema_path |> File.read!() |> Jason.decode!())["$defs"]["approval"]["description"]

    assert description =~
             "raised by a turn on this socket, or asked in the Fermix app with no turn"

    assert description =~ "Sent again after server_hello, with ttl_s the seconds it has left"
  end

  defp companion_only(type), do: Map.get(@companion_only_fields, type, [])

  defp minimal_client_payloads do
    %{
      "dictation_start" => %{"dictation_id" => "d-mac-1"},
      "dictation_audio" => %{"dictation_id" => "d-mac-1", "audio" => "AAA="},
      "dictation_finish" => %{"dictation_id" => "d-mac-1"},
      "dictation_cancel" => %{"dictation_id" => "d-mac-1"},
      "msg" => %{
        "client_msg_id" => "c",
        "profile_id" => "main",
        "text" => "hi",
        "attach_ids" => []
      },
      "command" => %{"client_msg_id" => "c", "profile_id" => "main", "name" => "help"},
      "cancel" => %{"profile_id" => "main", "client_msg_id" => "c"},
      "history_pull" => %{"profile_id" => "main", "limit" => 5},
      "history_search" => %{"profile_id" => "main", "query" => "q", "limit" => 5},
      "read_state" => %{"profile_id" => "main", "read_up_to_seq" => 0},
      "media_fetch" => %{"profile_id" => "main", "ref" => String.duplicate("a", 64)},
      "media_release" => %{"profile_id" => "main", "ref" => String.duplicate("a", 64)},
      "proposal_answer" => %{
        "client_msg_id" => "c",
        "profile_id" => "main",
        "proposal_id" => "cpr_1",
        "decision" => "confirm"
      },
      "checklists_pull" => %{"profile_id" => "main"},
      "checklist_pull" => %{"profile_id" => "main", "list_id" => "ck_0123456789"},
      "checklist_edit" => %{
        "client_msg_id" => "c",
        "profile_id" => "main",
        "op" => %{"op" => "clear_done"}
      },
      "attach_file" => %{
        "attach_id" => "a",
        "kind" => "file",
        "mime" => "application/pdf",
        "size_bytes" => 0,
        "sha256" => String.duplicate("a", 64)
      },
      "trips_pull" => %{"profile_id" => "main"},
      "trip_pull" => %{"profile_id" => "main", "trip_id" => "tr_0123456789"},
      "trip_edit" => %{
        "client_msg_id" => "c",
        "profile_id" => "main",
        "op" => %{"op" => "remove_trip"}
      },
      "trip_share" => %{
        "client_msg_id" => "c",
        "profile_id" => "main",
        "trip_id" => "tr_0123456789"
      }
    }
  end

  # Every trip and row id the goldens carry, wherever it sits.
  defp golden_trip_ids(frames) do
    frames
    |> Enum.flat_map(&json_strings/1)
    |> Enum.filter(&String.starts_with?(&1, ["tr_", "ti_"]))
    |> Enum.uniq()
  end

  defp json_strings(value) when is_map(value),
    do: Enum.flat_map(value, fn {key, sub} -> [key | json_strings(sub)] end)

  defp json_strings(value) when is_list(value), do: Enum.flat_map(value, &json_strings/1)
  defp json_strings(value) when is_binary(value), do: [value]
  defp json_strings(_value), do: []

  # Every place a golden trip's row or a golden device op carries.
  defp golden_trip_places(frames) do
    for frame <- frames,
        row <- Map.get(Map.get(frame, "trip", %{}), "rows", []) ++ [Map.get(frame, "op", %{})],
        place = Map.get(row, "place"),
        is_map(place),
        do: place
  end

  defp row_payload do
    %{
      "profile_id" => "main",
      "server_seq" => 1,
      "role" => "assistant",
      "text" => "x",
      "ts" => "2026-09-25T09:00:00Z",
      "media_refs" => []
    }
  end

  # A golden place back as the search's record: the same names, atom keyed.
  defp record(place) when is_map(place),
    do: Map.new(place, fn {key, value} -> {String.to_existing_atom(key), record(value)} end)

  defp record(value), do: value

  defp fixture_payloads(path) do
    path
    |> jsonl()
    |> Enum.uniq_by(& &1["type"])
    |> Enum.map(&{&1["type"], Map.delete(&1, "type")})
  end

  defp fixture_types(path), do: path |> jsonl() |> MapSet.new(& &1["type"])

  # Every golden events block, as a reply, a row or a history message carries it.
  defp golden_event_blocks(frames), do: golden_blocks(frames, "events")

  defp golden_blocks(frames, type) do
    for frame <- frames,
        row <- [frame | Map.get(frame, "messages", [])],
        %{"type" => ^type} = block <- Map.get(row, "blocks", []),
        do: block
  end

  # The cards the engine makes of the goldens' events, stated on 2026-11-12 at
  # 10:05 in New York: the stored dentist, the agenda of four, the cancelled
  # dinner and the snoozed call, each the record its tool returns.
  defp engine_cards do
    now = ~U[2026-11-12 15:05:00Z]

    plan = fn kind, form ->
      kind |> Defaults.plan_for(form) |> elem(1) |> Defaults.encode_plan()
    end

    dentist =
      golden_event("evt_k2m4q7xd3np5rtwa", "Dentist", "appointment", %{
        local_date: ~D[2026-11-13],
        local_time: ~T[10:30:00],
        next_occurrence_on: ~D[2026-11-13],
        reminder_plan: plan.("appointment", "datetime")
      })

    birthday =
      golden_event("evt_b7c3n5q2w4e6r2ta", "Mum's birthday", "birthday", %{
        recurrence_kind: "yearly",
        recurrence_month: 11,
        recurrence_day: 16,
        next_occurrence_on: ~D[2026-11-16],
        reminder_plan: plan.("birthday", "date")
      })

    car =
      golden_event("evt_c4r5e6g7a2b3d4fh", "Car registration due", "deadline", %{
        local_date: ~D[2026-11-19],
        next_occurrence_on: ~D[2026-11-19],
        reminder_plan: plan.("deadline", "date")
      })

    dinner =
      golden_event("evt_d2n3r4s5m6w7q2xz", "Dinner with Sam", "appointment", %{
        local_date: ~D[2026-11-24],
        local_time: ~T[18:30:00],
        next_occurrence_on: ~D[2026-11-24],
        reminder_plan: plan.("appointment", "datetime")
      })

    bank =
      golden_event("evt_m3k4l5n6p7q2r3sa", "Call the bank", "explicit_reminder", %{
        local_date: ~D[2026-11-12],
        local_time: ~T[15:00:00],
        next_occurrence_on: ~D[2026-11-12],
        reminder_plan: plan.("explicit_reminder", "datetime")
      })

    snooze = %{
      status: :created,
      reminder: %{scheduled_for: ~U[2026-11-12 20:40:00Z], delivery_platform: "telegram"},
      event: bank,
      timezone: "America/New_York",
      source: %{},
      superseded: []
    }

    stored = %{
      status: :created,
      event: dentist,
      reminders: [%{}],
      stated_as: Registry.stated_as(dentist, now)
    }

    [
      Card.stored(stored),
      Card.cancelled(%{dinner | status: "cancelled"}, now),
      Card.snoozed(snooze, now)
      | Enum.map([dentist, birthday, car, dinner], &Card.listed(&1, now))
    ]
    |> Enum.map(fn {:ok, card} -> card end)
  end

  defp golden_event(id, title, kind, attrs) do
    Map.merge(
      %{
        id: id,
        title: title,
        kind: kind,
        status: "active",
        timezone: "America/New_York",
        recurrence_kind: "once",
        recurrence_month: nil,
        recurrence_day: nil,
        local_date: nil,
        local_time: nil,
        next_occurrence_on: nil,
        delivery_platform: "telegram",
        next_reminder_at: ~U[2026-11-12 16:00:00Z]
      },
      attrs
    )
  end

  defp fixture_lines(path), do: path |> File.read!() |> String.split("\n", trim: true)

  defp jsonl(path), do: path |> fixture_lines() |> Enum.map(&Jason.decode!/1)

  # What is wrong with a golden reply that echoes card `id` in `text`: no
  # golden card, no golden end, or words that do not repeat its end.
  defp echo_problems(id, text, cards, ends) do
    outcomes = Map.get(ends, id, [])
    card = if id in cards, do: [], else: ["#{id} echoes no golden card"]

    ended =
      if outcomes == [], do: ["#{id} echoes a card no golden approval_resolved ends"], else: []

    words =
      for outcome <- outcomes,
          text not in Map.get(@echoes_by_end, outcome, []),
          do: "#{inspect(text)} does not repeat how #{id} ended, #{outcome}"

    card ++ ended ++ words
  end

  # A PROTOCOL.md section up to the next heading, its whitespace squashed.
  defp section(protocol, heading) do
    [_before, rest] = String.split(protocol, heading <> "\n", parts: 2)
    [section | _rest] = String.split(rest, "\n#", parts: 2)
    String.replace(section, ~r/\s+/, " ")
  end

  # The time each golden row and history message gives its seq.
  defp stored_times(server) do
    rows = for %{"type" => "row"} = row <- server, do: row

    messages =
      for %{"type" => "history_page", "messages" => messages} <- server,
          message <- messages,
          do: message

    Map.new(rows ++ messages, &{&1["server_seq"], &1["ts"]})
  end

  defp ref(name), do: %{"$ref" => "#/$defs/#{name}"}

  defp null_typed_paths(schema, path) when is_map(schema) do
    Enum.flat_map(schema, fn {key, value} -> null_typed_paths(key, value, path) end)
  end

  defp null_typed_paths(schema, path) when is_list(schema) do
    schema
    |> Enum.with_index()
    |> Enum.flat_map(fn {value, index} -> null_typed_paths(value, "#{path}/#{index}") end)
  end

  defp null_typed_paths(_scalar, _path), do: []

  defp null_typed_paths("type", "null", path), do: ["#{path}/type"]

  defp null_typed_paths("type", types, path) when is_list(types) do
    if "null" in types, do: ["#{path}/type"], else: []
  end

  defp null_typed_paths(key, value, path), do: null_typed_paths(value, "#{path}/#{key}")

  # A bounded validator for exactly the JSON Schema vocabulary this export uses.
  # Anything outside it fails loudly rather than passing unchecked, so extending
  # the schema with an unsupported keyword breaks this test instead of quietly
  # weakening the gate. Returns a list of problems; empty means valid.
  # `additionalProperties` is held only for a map with no named keys (a
  # checklist's `made`), so beside `properties` it fails loudly.
  defp schema_errors(_value, %{"additionalProperties" => _, "properties" => _}, _root),
    do: ["additionalProperties beside properties is outside this validator"]

  defp schema_errors(value, schema, root) when is_map(schema) do
    conditional_errors(schema, value, root) ++
      Enum.flat_map(Map.drop(schema, ["if", "then"]), &keyword_errors(&1, value, root))
  end

  defp conditional_errors(%{"if" => condition, "then" => branch}, value, root) do
    if schema_errors(value, condition, root) == [],
      do: schema_errors(value, branch, root),
      else: []
  end

  defp conditional_errors(_schema, _value, _root), do: []

  defp keyword_errors({"$ref", "#/$defs/" <> name}, value, root) do
    schema_errors(value, Map.fetch!(root["$defs"], name), root)
  end

  defp keyword_errors({"allOf", schemas}, value, root) do
    Enum.flat_map(schemas, &schema_errors(value, &1, root))
  end

  defp keyword_errors({"anyOf", schemas}, value, root) do
    if Enum.any?(schemas, &(schema_errors(value, &1, root) == [])),
      do: [],
      else: ["matched no anyOf branch"]
  end

  defp keyword_errors({"oneOf", schemas}, value, root) do
    case Enum.count(schemas, &(schema_errors(value, &1, root) == [])) do
      1 -> []
      matched -> ["matched #{matched} oneOf branches"]
    end
  end

  defp keyword_errors({"type", type}, value, _root) do
    if type?(value, type), do: [], else: ["expected #{type}, got #{inspect(value)}"]
  end

  defp keyword_errors({"required", keys}, value, _root) when is_map(value) do
    Enum.reject(keys, &Map.has_key?(value, &1)) |> Enum.map(&"missing #{&1}")
  end

  defp keyword_errors({"properties", properties}, value, root) when is_map(value) do
    Enum.flat_map(properties, fn {key, subschema} ->
      case Map.fetch(value, key) do
        {:ok, sub} -> Enum.map(schema_errors(sub, subschema, root), &"#{key}: #{&1}")
        :error -> []
      end
    end)
  end

  defp keyword_errors({"additionalProperties", subschema}, value, root) when is_map(value) do
    Enum.flat_map(value, fn {key, sub} ->
      Enum.map(schema_errors(sub, subschema, root), &"#{key}: #{&1}")
    end)
  end

  defp keyword_errors({"minProperties", min}, value, _root) when is_map(value) do
    if map_size(value) >= min, do: [], else: ["fewer than #{min} properties"]
  end

  defp keyword_errors({"maxProperties", max}, value, _root) when is_map(value) do
    if map_size(value) <= max, do: [], else: ["more than #{max} properties"]
  end

  defp keyword_errors({"items", subschema}, value, root) when is_list(value) do
    Enum.flat_map(value, &schema_errors(&1, subschema, root))
  end

  defp keyword_errors({"minItems", min}, value, _root) when is_list(value) do
    if length(value) >= min, do: [], else: ["fewer than #{min} items"]
  end

  defp keyword_errors({"maxItems", max}, value, _root) when is_list(value) do
    if length(value) <= max, do: [], else: ["more than #{max} items"]
  end

  defp keyword_errors({"enum", allowed}, value, _root) do
    if value in allowed, do: [], else: ["#{inspect(value)} outside enum"]
  end

  defp keyword_errors({"const", expected}, value, _root) do
    if value == expected, do: [], else: ["#{inspect(value)} is not #{inspect(expected)}"]
  end

  defp keyword_errors({"minLength", min}, value, _root) when is_binary(value) do
    if String.length(value) >= min, do: [], else: ["shorter than #{min}"]
  end

  defp keyword_errors({"maxLength", max}, value, _root) when is_binary(value) do
    if String.length(value) <= max, do: [], else: ["longer than #{max}"]
  end

  defp keyword_errors({"pattern", pattern}, value, _root) when is_binary(value) do
    if Regex.match?(Regex.compile!(pattern), value), do: [], else: ["does not match #{pattern}"]
  end

  defp keyword_errors({"minimum", min}, value, _root) when is_number(value) do
    if value >= min, do: [], else: ["below #{min}"]
  end

  defp keyword_errors({"maximum", max}, value, _root) when is_number(value) do
    if value <= max, do: [], else: ["above #{max}"]
  end

  defp keyword_errors({keyword, _constraint}, _value, _root)
       when keyword in ~w(required properties additionalProperties minProperties maxProperties
                          items minItems maxItems minLength maxLength pattern minimum maximum) do
    []
  end

  defp keyword_errors({keyword, _constraint}, _value, _root) do
    if keyword in @inert_keywords or String.starts_with?(keyword, "x-"),
      do: [],
      else: ["unsupported schema keyword #{keyword}"]
  end

  defp type?(value, "object"), do: is_map(value)
  defp type?(value, "array"), do: is_list(value)
  defp type?(value, "string"), do: is_binary(value)
  defp type?(value, "integer"), do: is_integer(value)
  defp type?(value, "number"), do: is_number(value)
  defp type?(value, "boolean"), do: is_boolean(value)
end
