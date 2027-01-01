defmodule FermixCore.Companion.ProtocolTest do
  use ExUnit.Case, async: true

  alias FermixCore.Companion.Protocol

  test "publishes the version window, the line cap and the ordered catalogs" do
    assert Protocol.protocol_version() == 10
    assert Protocol.supported_version_range() == {7, 10}
    assert Protocol.max_line_bytes() == 65_536

    assert Protocol.client_events() ==
             ~w(client_hello msg command cancel history_pull history_search read_state
                media_fetch media_release proposal_answer checklists_pull checklist_pull
                checklist_edit attach_file trips_pull trip_pull trip_edit trip_share
                dictation_start dictation_audio dictation_finish dictation_cancel
                dictation_prepare dictation_release)

    assert Protocol.server_events() ==
             ~w(server_hello accepted turn_started text_delta tool_event reasoning text_done
                turn_error turn_done row row_updated approval approval_resolved read_state
                history_page search_results media_path media_missing proposal proposal_resolved
                home_status_changed checklists checklist attach_status trips trip trip_shared
                dictation_started dictation_text dictation_ended error)
  end

  # M56 §6: a turn that ends with no reply needs a frame an older client would
  # not survive, so it goes only to a connection that declared version 2; the
  # media grant and the changed row (M66) only to one that declared 3; what a
  # turn is reasoning and the owner's lists (M85) only to one that declared 6;
  # a file's answer only to one that declared 7; the owner's trips (M89) only
  # to one that declared 8; live dictation only to one that declared 9.
  test "every server event names the version that brought it" do
    later = %{
      "turn_done" => 2,
      "row_updated" => 3,
      "media_path" => 3,
      "media_missing" => 3,
      "proposal" => 4,
      "proposal_resolved" => 4,
      "reasoning" => 6,
      "home_status_changed" => 6,
      "checklists" => 6,
      "checklist" => 6,
      "attach_status" => 7,
      "trips" => 8,
      "trip" => 8,
      "trip_shared" => 8,
      "dictation_started" => 9,
      "dictation_text" => 9,
      "dictation_ended" => 9
    }

    for type <- Protocol.server_events() do
      assert Protocol.server_event_version(type) == Map.get(later, type, 1),
             "#{type} names the wrong version"
    end

    for type <- Map.keys(later), do: refute(type in Protocol.shared_server_events())
  end

  test "every client event names the version that brought it: the media grant 3, the answer 4" do
    later = %{
      "media_fetch" => 3,
      "media_release" => 3,
      "proposal_answer" => 4,
      "checklists_pull" => 6,
      "checklist_pull" => 6,
      "checklist_edit" => 6,
      "attach_file" => 7,
      "trips_pull" => 8,
      "trip_pull" => 8,
      "trip_edit" => 8,
      "trip_share" => 8,
      "dictation_start" => 9,
      "dictation_audio" => 9,
      "dictation_finish" => 9,
      "dictation_cancel" => 9,
      "dictation_prepare" => 10,
      "dictation_release" => 10
    }

    for type <- Protocol.client_events() do
      assert Protocol.client_event_version(type) == Map.get(later, type, 1),
             "#{type} names the wrong version"
    end

    refute "media_fetch" in Protocol.shared_client_events()
    refute "proposal_answer" in Protocol.shared_client_events()
    refute "checklist_edit" in Protocol.shared_client_events()
    refute "attach_file" in Protocol.shared_client_events()
    assert_raise ArgumentError, fn -> Protocol.client_event_version("ping") end
  end

  # Version 6: Always On's state changed, and the client reads `home.status`
  # over management for what it is now, so the notice carries nothing.
  test "home_status_changed carries nothing, and refuses any field" do
    assert {:ok, line} = Protocol.encode_server_event("home_status_changed", %{})
    assert Jason.decode!(line) == %{"type" => "home_status_changed"}

    assert {:error, {:invalid_field, "state"}} =
             Protocol.encode_server_event("home_status_changed", %{"state" => "on"})

    refute "home_status_changed" in Protocol.shared_server_events()
  end

  # M85 §07: the wire holds what a list event is carried in, by the engine's
  # ids; the op itself is the Registry's to judge, with its sentence.
  describe "the owner's lists (version 6)" do
    @list_id "ck_4q8m2x7v1d"
    @row_id "ci_8f3k2m9q1x"

    test "a pull names a list by its id, and removed is a boolean" do
      pull = %{"profile_id" => "main", "list_id" => @list_id}

      assert :ok = Protocol.validate_client_payload("checklist_pull", pull)

      assert :ok =
               Protocol.validate_client_payload("checklist_pull", Map.put(pull, "removed", true))

      for bad <- [
            %{pull | "list_id" => "Groceries"},
            %{pull | "list_id" => @row_id},
            Map.put(pull, "removed", "yes")
          ] do
        assert {:error, {:invalid_field, _field}} =
                 Protocol.validate_client_payload("checklist_pull", bad)
      end
    end

    test "an edit carries one op object, its id bounded as the store keeps it" do
      edit = %{
        "client_msg_id" => "mac-1",
        "profile_id" => "main",
        "list_id" => @list_id,
        "op" => %{"op" => "check", "row_id" => @row_id}
      }

      assert :ok = Protocol.validate_client_payload("checklist_edit", edit)
      assert :ok = Protocol.validate_client_payload("checklist_edit", Map.delete(edit, "list_id"))

      long = String.duplicate("a", Protocol.max_checklist_msg_id() + 1)

      for {field, bad} <- [
            {"op", %{edit | "op" => "check"}},
            {"op", %{edit | "op" => %{"row_id" => @row_id}}},
            {"op", %{edit | "op" => %{"op" => ""}}},
            {"list_id", %{edit | "list_id" => "Groceries"}},
            {"client_msg_id", %{edit | "client_msg_id" => long}}
          ] do
        assert {:error, {:invalid_field, ^field}} =
                 Protocol.validate_client_payload("checklist_edit", bad)
      end
    end

    test "a pushed list is whole, without a null, and a removed row says when" do
      item = %{"row_id" => @row_id, "kind" => "item", "text" => "Bread", "done" => false}
      list = %{"list_id" => @list_id, "title" => "Groceries", "rev" => 3, "rows" => [item]}
      event = %{"profile_id" => "main", "list" => list}

      assert {:ok, _line} = Protocol.encode_server_event("checklist", event)

      removed = Map.put(item, "removed_at", "2031-06-02T14:05:00.000000Z")

      assert {:ok, _line} =
               Protocol.encode_server_event(
                 "checklist",
                 put_in(event, ["list", "removed"], [removed])
               )

      for bad <- [
            put_in(event, ["list", "removed"], [item]),
            put_in(event, ["list", "rows"], [Map.put(item, "note", nil)]),
            put_in(event, ["list", "rows"], [%{item | "kind" => "task"}]),
            put_in(event, ["list", "list_id"], "Groceries")
          ] do
        assert {:error, {:invalid_field, "list"}} = Protocol.encode_server_event("checklist", bad)
      end

      assert {:error, {:invalid_field, "made"}} =
               Protocol.encode_server_event("checklist", Map.put(event, "made", %{}))
    end

    test "the index lists each list by id with its counts" do
      entry = %{
        "list_id" => @list_id,
        "title" => "Groceries",
        "open" => 2,
        "done" => 1,
        "rev" => 7
      }

      assert {:ok, _line} =
               Protocol.encode_server_event("checklists", %{
                 "profile_id" => "main",
                 "lists" => [entry]
               })

      for bad <- [
            Map.delete(entry, "rev"),
            %{entry | "open" => -1},
            Map.put(entry, "folder", nil)
          ] do
        assert {:error, {:invalid_field, "lists"}} =
                 Protocol.encode_server_event("checklists", %{
                   "profile_id" => "main",
                   "lists" => [bad]
                 })
      end
    end
  end

  # M89 §06: the lists' family again for the owner's trips, on version 8; the
  # wire holds what an event is carried in, the op is the Registry's to judge.
  describe "the owner's trips (version 8)" do
    @trip_id "tr_4q8m2x7v1d"
    @day_id "ti_7h2k9m4p1c"
    @stop_id "ti_5w7p0t4n6b"
    @place %{
      "name" => "Torre de Vale Escuro",
      "location" => %{"latitude" => 38.5412, "longitude" => -27.2105}
    }

    test "the four client events and the three server events are version 8's, the owner's" do
      for type <- ~w(trips_pull trip_pull trip_edit trip_share) do
        assert Protocol.client_event_version(type) == 8
        refute type in Protocol.shared_client_events()
      end

      for type <- ~w(trips trip trip_shared) do
        assert Protocol.server_event_version(type) == 8
        assert type in Protocol.owner_server_events()
        refute type in Protocol.shared_server_events()
      end
    end

    test "a pull names a trip by its id, and removed is a boolean" do
      pull = %{"profile_id" => "main", "trip_id" => @trip_id}

      assert :ok = Protocol.validate_client_payload("trips_pull", %{"profile_id" => "main"})
      assert :ok = Protocol.validate_client_payload("trip_pull", pull)
      assert :ok = Protocol.validate_client_payload("trip_pull", Map.put(pull, "removed", true))

      for bad <- [
            %{pull | "trip_id" => "Varonne"},
            %{pull | "trip_id" => "ck_4q8m2x7v1d"},
            %{pull | "trip_id" => @day_id},
            Map.put(pull, "removed", "yes")
          ] do
        assert {:error, {:invalid_field, _field}} =
                 Protocol.validate_client_payload("trip_pull", bad)
      end
    end

    test "an edit carries one op object, its id bounded as the store keeps it" do
      edit = %{
        "client_msg_id" => "mac-61",
        "profile_id" => "main",
        "trip_id" => @trip_id,
        "op" => %{"op" => "remove", "row_id" => @stop_id}
      }

      assert :ok = Protocol.validate_client_payload("trip_edit", edit)
      assert :ok = Protocol.validate_client_payload("trip_edit", Map.delete(edit, "trip_id"))

      long = String.duplicate("a", Protocol.max_trip_msg_id() + 1)

      for {field, bad} <- [
            {"op", %{edit | "op" => "remove"}},
            {"op", %{edit | "op" => %{"row_id" => @stop_id}}},
            {"op", %{edit | "op" => %{"op" => ""}}},
            {"trip_id", %{edit | "trip_id" => "Varonne"}},
            {"client_msg_id", %{edit | "client_msg_id" => long}}
          ] do
        assert {:error, {:invalid_field, ^field}} =
                 Protocol.validate_client_payload("trip_edit", bad)
      end
    end

    test "a share names the trip and its own client_msg_id" do
      share = %{"client_msg_id" => "mac-78", "profile_id" => "main", "trip_id" => @trip_id}

      assert :ok = Protocol.validate_client_payload("trip_share", share)

      for {field, bad} <- [
            {"trip_id", %{share | "trip_id" => "Varonne"}},
            {"client_msg_id", %{share | "client_msg_id" => ""}}
          ] do
        assert {:error, {:invalid_field, ^field}} =
                 Protocol.validate_client_payload("trip_share", bad)
      end

      assert {:error, {:missing_field, "trip_id"}} =
               Protocol.validate_client_payload("trip_share", Map.delete(share, "trip_id"))
    end

    test "a pushed trip is whole, without a null: days with their dates, stops with their place" do
      day = %{"row_id" => @day_id, "kind" => "day", "text" => "Old town", "date" => "2031-07-05"}

      stop = %{
        "row_id" => @stop_id,
        "kind" => "stop",
        "text" => "Torre de Vale Escuro",
        "time" => "10:00",
        "duration" => 90,
        "fixed" => true,
        "note" => "Tickets at the gate",
        "leg_m" => 380,
        "place" => @place
      }

      trip = %{
        "trip_id" => @trip_id,
        "title" => "Varonne weekend",
        "rev" => 3,
        "starts_on" => "2031-07-05",
        "timezone" => "Europe/Lisbon",
        "rows" => [day, stop, %{"row_id" => "ti_3d8f1q6z2x", "kind" => "stop", "text" => "Fish"}]
      }

      event = %{"profile_id" => "main", "trip" => trip}
      assert {:ok, _line} = Protocol.encode_server_event("trip", event)

      assert {:ok, _line} =
               Protocol.encode_server_event("trip", Map.put(event, "made", %{"a" => @stop_id}))

      gone = Map.put(stop, "removed_at", "2031-06-02T14:05:00.000000Z")
      removed = trip |> Map.put("removed", [gone]) |> Map.put("removed_at", gone["removed_at"])
      assert {:ok, _line} = Protocol.encode_server_event("trip", %{event | "trip" => removed})

      for bad <- [
            Map.put(trip, "removed", [stop]),
            %{trip | "rows" => [%{day | "kind" => "night"}]},
            %{trip | "rows" => [%{stop | "fixed" => false}]},
            %{trip | "rows" => [%{stop | "time" => "25:00"}]},
            %{trip | "rows" => [%{stop | "leg_m" => -1}]},
            %{trip | "rows" => [Map.delete(stop, "text")]},
            %{trip | "rows" => [Map.put(stop, "note", nil)]},
            %{trip | "rows" => [%{stop | "place" => Map.delete(@place, "location")}]},
            %{trip | "rows" => [%{stop | "row_id" => "ci_5w7p0t4n6b"}]},
            %{trip | "trip_id" => "Varonne"}
          ] do
        assert {:error, {:invalid_field, "trip"}} =
                 Protocol.encode_server_event("trip", %{event | "trip" => bad})
      end

      assert {:error, {:invalid_field, "made"}} =
               Protocol.encode_server_event("trip", Map.put(event, "made", %{}))
    end

    # M89: a day's town, as the engine found it; never on a stop or a
    # removed row, never with a null or a point out of range.
    test "a day carries its town whole, and only a day" do
      town = %{
        "name" => "Varonne, Ostrel, Varonia",
        "latitude" => 38.5418,
        "longitude" => -27.2093,
        "radius_meters" => 2_140
      }

      day = %{"row_id" => @day_id, "kind" => "day", "town" => town}
      stop = %{"row_id" => @stop_id, "kind" => "stop", "text" => "Fish"}
      trip = %{"trip_id" => @trip_id, "title" => "Varonne weekend", "rev" => 3, "rows" => [day]}
      event = %{"profile_id" => "main", "trip" => trip}

      assert {:ok, _line} = Protocol.encode_server_event("trip", event)

      gone = Map.put(day, "removed_at", "2031-06-02T14:05:00.000000Z")

      for bad <- [
            %{trip | "rows" => [day, Map.put(stop, "town", town)]},
            Map.put(trip, "removed", [gone]),
            %{trip | "rows" => [%{day | "town" => Map.delete(town, "radius_meters")}]},
            %{trip | "rows" => [%{day | "town" => %{town | "radius_meters" => 0}}]},
            %{trip | "rows" => [%{day | "town" => %{town | "radius_meters" => 2.5}}]},
            %{trip | "rows" => [%{day | "town" => %{town | "latitude" => 91}}]},
            %{trip | "rows" => [%{day | "town" => %{town | "name" => ""}}]},
            %{
              trip
              | "rows" => [%{day | "town" => %{town | "name" => String.duplicate("a", 121)}}]
            },
            %{trip | "rows" => [%{day | "town" => %{town | "name" => nil}}]},
            %{trip | "rows" => [%{day | "town" => Map.put(town, "words", "Varonne")}]},
            %{trip | "rows" => [%{day | "town" => "Varonne"}]}
          ] do
        assert {:error, {:invalid_field, "trip"}} =
                 Protocol.encode_server_event("trip", %{event | "trip" => bad}),
               inspect(bad)
      end
    end

    test "the index lists each trip by id with its days, stops, rev, dates and past" do
      entry = %{
        "trip_id" => @trip_id,
        "title" => "Varonne weekend",
        "days" => 2,
        "stops" => 5,
        "rev" => 3,
        "starts_on" => "2031-07-05",
        "ends_on" => "2031-07-06"
      }

      index = &Protocol.encode_server_event("trips", %{"profile_id" => "main", "trips" => &1})
      assert {:ok, _line} = index.([entry])
      assert {:ok, _line} = index.([Map.drop(entry, ~w(starts_on ends_on))])
      assert {:ok, _line} = index.([])
      # D14: a trip that is over says so, and only that way.
      assert {:ok, _line} = index.([Map.put(entry, "past", true)])

      for bad <- [
            Map.delete(entry, "rev"),
            %{entry | "days" => 0},
            %{entry | "ends_on" => "6 July"},
            Map.put(entry, "starts_on", nil),
            Map.put(entry, "past", false),
            Map.put(entry, "past", "yes")
          ] do
        assert {:error, {:invalid_field, "trips"}} = index.([bad])
      end
    end

    test "trip_shared answers a share with its id, the trip's rev and its shared text" do
      shared = %{
        "profile_id" => "main",
        "client_msg_id" => "mac-78",
        "trip_id" => @trip_id,
        "rev" => 3,
        "text" => "Varonne weekend, Sat 5 to Sun 6 Jul 2031"
      }

      assert {:ok, _line} = Protocol.encode_server_event("trip_shared", shared)

      for {field, bad} <- [
            {"text", %{shared | "text" => ""}},
            {"rev", %{shared | "rev" => -1}},
            {"trip_id", %{shared | "trip_id" => @day_id}}
          ] do
        assert {:error, {:invalid_field, ^field}} =
                 Protocol.encode_server_event("trip_shared", bad)
      end
    end
  end

  test "turn_done names the turn it ends and nothing else" do
    assert {:ok, line} = Protocol.encode_server_event("turn_done", %{"turn_id" => "turn-mac-1"})
    assert Jason.decode!(line) == %{"type" => "turn_done", "turn_id" => "turn-mac-1"}

    assert {:error, {:missing_field, "turn_id"}} =
             Protocol.encode_server_event("turn_done", %{})

    assert {:error, {:invalid_field, "turn_id"}} =
             Protocol.encode_server_event("turn_done", %{"turn_id" => ""})
  end

  # Version 6: a tool's start says what the step is, in at most 120 bytes of
  # text, and a stop or a start from an older daemon says nothing.
  test "a tool_event carries an optional activity of at most 120 bytes" do
    start = %{"turn_id" => "t", "tool" => "web_search", "phase" => "start"}
    words = String.duplicate("é", 60)

    assert Protocol.max_activity_bytes() == 120
    assert {:ok, _line} = Protocol.encode_server_event("tool_event", start)

    assert {:ok, line} =
             Protocol.encode_server_event("tool_event", Map.put(start, "activity", words))

    assert %{"activity" => ^words} = Jason.decode!(line)

    for bad <- ["", words <> "a", 1, <<0xFF>>] do
      assert {:error, {:invalid_field, "activity"}} =
               Protocol.encode_server_event("tool_event", Map.put(start, "activity", bad)),
             inspect(bad)
    end
  end

  # Version 6: a step's reasoning summary, nonempty text of at most 4,096 bytes.
  test "reasoning names its turn and carries nonempty text of at most 4,096 bytes" do
    text = String.duplicate("ab", 2_048)

    assert Protocol.max_reasoning_bytes() == 4_096

    assert {:ok, line} =
             Protocol.encode_server_event("reasoning", %{"turn_id" => "t", "text" => text})

    assert Jason.decode!(line) == %{"type" => "reasoning", "turn_id" => "t", "text" => text}

    assert {:error, {:missing_field, "text"}} =
             Protocol.encode_server_event("reasoning", %{"turn_id" => "t"})

    assert {:error, {:missing_field, "turn_id"}} =
             Protocol.encode_server_event("reasoning", %{"text" => "x"})

    for bad <- ["", text <> "a", 1] do
      assert {:error, {:invalid_field, "text"}} =
               Protocol.encode_server_event("reasoning", %{"turn_id" => "t", "text" => bad}),
             inspect(bad)
    end
  end

  test "the shared chat events are a subset of both catalogs" do
    assert Protocol.shared_client_events() -- Protocol.client_events() == []
    assert Protocol.shared_server_events() -- Protocol.server_events() == []
    refute "history_pull" in Protocol.shared_client_events()
    refute "history_page" in Protocol.shared_server_events()
    assert "cancel" in Protocol.shared_client_events()
    assert "row" in Protocol.shared_server_events()
  end

  # Live dictation: the wire holds an id, whole samples within the bound, the
  # whole text within the bound, and an end that says why in the engine's words.
  describe "live dictation (version 9)" do
    @id "d-mac_1"

    defp audio(bytes), do: Base.encode64(:binary.copy(<<7>>, bytes))
    defp sound(audio), do: %{"dictation_id" => @id, "audio" => audio}
    defp client(type, payload), do: Protocol.validate_client_payload(type, payload)
    defp server(type, payload), do: Protocol.validate_server_payload(type, payload)

    test "its events are the owner's and no phone's" do
      for type <- ~w(dictation_start dictation_audio dictation_finish dictation_cancel) do
        refute type in Protocol.shared_client_events()
      end

      for type <- ~w(dictation_started dictation_text dictation_ended) do
        assert type in Protocol.owner_server_events()
        refute type in Protocol.shared_server_events()
      end
    end

    test "every client event names its dictation by a bounded id" do
      longest = String.duplicate("a", 64)

      for type <- ~w(dictation_start dictation_finish dictation_cancel), id <- [@id, longest] do
        assert :ok = client(type, %{"dictation_id" => id})
      end

      for type <- ~w(dictation_start dictation_audio dictation_finish dictation_cancel),
          bad <- ["", longest <> "a", "a b", "../d", "d\n", 7] do
        assert {:error, {:invalid_field, "dictation_id"}} =
                 client(type, %{"dictation_id" => bad, "audio" => audio(2)}),
               inspect({type, bad})
      end
    end

    test "sound is whole samples, a second of them at most, in base64" do
      most = Protocol.max_dictation_audio_bytes()
      assert most == 32_000

      for bytes <- [2, 640, most],
          do: assert(:ok = client("dictation_audio", sound(audio(bytes))))

      for bad <- [audio(1), audio(641), audio(most + 2), "", "not base64!", "AAA", 7, ["AAA="]] do
        assert {:error, {:invalid_field, "audio"}} = client("dictation_audio", sound(bad)),
               inspect(bad, printable_limit: 20)
      end
    end

    test "the longest sound fits in one line" do
      line = Jason.encode!(Map.put(sound(audio(32_000)), "type", "dictation_audio"))
      assert byte_size(line) < Protocol.max_line_bytes()
      assert {:ok, %{type: "dictation_audio"}} = Protocol.decode_client_event(line)
    end

    test "the text is whole and bounded in bytes, and may be none" do
      most = Protocol.max_dictation_text_bytes()
      assert most == 24_576

      for text <- ["", "Tell Anna", String.duplicate("é", div(most, 2))] do
        assert :ok = server("dictation_text", %{"dictation_id" => @id, "text" => text})
      end

      for bad <- [String.duplicate("é", div(most, 2)) <> "a", <<255>>, 7] do
        assert {:error, {:invalid_field, "text"}} =
                 server("dictation_text", %{"dictation_id" => @id, "text" => bad})
      end
    end

    test "a start names the provider" do
      started = %{"dictation_id" => @id, "provider" => "OpenAI"}
      assert :ok = server("dictation_started", started)

      assert {:error, {:invalid_field, "provider"}} =
               server("dictation_started", %{started | "provider" => ""})
    end

    test "every end but done says why, and the three Voice settings puts right say so" do
      settings = Protocol.dictation_settings_reasons()
      assert settings == ~w(not_configured not_live provider_refused)

      for reason <- Protocol.dictation_reasons() -- ["done"] do
        action = if reason in settings, do: %{"action" => "voice_settings"}, else: %{}

        ended =
          Map.merge(%{"dictation_id" => @id, "reason" => reason, "message" => "Why."}, action)

        assert :ok = server("dictation_ended", ended)

        assert {:error, {:invalid_field, "message"}} =
                 server("dictation_ended", Map.delete(ended, "message"))

        flipped =
          if reason in settings,
            do: Map.delete(ended, "action"),
            else: Map.put(ended, "action", "voice_settings")

        assert {:error, {:invalid_field, "action"}} = server("dictation_ended", flipped)
      end

      done = %{"dictation_id" => @id, "reason" => "done"}
      assert :ok = server("dictation_ended", done)

      assert {:error, {:invalid_field, "message"}} =
               server("dictation_ended", Map.put(done, "message", "Why."))

      assert {:error, {:invalid_field, "reason"}} =
               server("dictation_ended", %{done | "reason" => "stopped"})
    end
  end

  # They name no dictation, since there is none yet; and like any event they
  # may carry a field a later client adds.
  describe "a dictation that may be near (version 10)" do
    test "each of its two events needs nothing, and is no phone's" do
      for type <- ~w(dictation_prepare dictation_release) do
        assert Protocol.client_event_version(type) == 10
        refute type in Protocol.shared_client_events()
        assert {:ok, %{type: ^type, payload: payload}} = decode(%{"type" => type})
        assert payload == %{}
        assert :ok = client(type, %{"later" => 1})
      end
    end
  end

  test "negotiates directionally, versions 7 to 10 all accepted, version 6 too old" do
    for version <- 7..10, do: assert({:ok, ^version} = Protocol.negotiate(version))
    assert {:error, :client_too_old} = Protocol.negotiate(6)
    assert {:error, :client_too_new} = Protocol.negotiate(11)
  end

  # M97 §3.4: the window runs both ways. A newer client that still speaks
  # the daemon's newest is served it; one that does not, or says nothing of
  # what it still speaks, is refused as before; an older one is never
  # served up, whatever it says.
  test "a newer client that still speaks the daemon's newest is served it" do
    assert {:ok, 10} = Protocol.negotiate(12, 10)
    assert {:ok, 10} = Protocol.negotiate(11, 3)
    assert {:ok, 7} = Protocol.negotiate(7, 7)
    assert {:error, :client_too_new} = Protocol.negotiate(12, 11)
    assert {:error, :client_too_new} = Protocol.negotiate(12, nil)
    assert {:error, :client_too_old} = Protocol.negotiate(6, 6)
  end

  test "client_hello takes the oldest version it speaks only at most its own" do
    assert {:ok, %{payload: %{"min_protocol_version" => 7}}} =
             Protocol.decode_client_event(
               ~s({"type":"client_hello","protocol_version":9,"min_protocol_version":7})
             )

    for min <- [0, 10, "7", nil] do
      line =
        Jason.encode!(%{type: "client_hello", protocol_version: 9, min_protocol_version: min})

      assert {:error, {:invalid_field, "min_protocol_version"}} =
               Protocol.decode_client_event(line),
             inspect(min)
    end

    assert {:ok, _line} =
             Protocol.encode_server_event("server_hello", %{
               "min_version" => 7,
               "max_version" => 10,
               "protocol_version" => 10,
               "role" => "primary"
             })

    assert {:error, {:invalid_field, "protocol_version"}} =
             Protocol.encode_server_event("server_hello", %{
               "min_version" => 7,
               "max_version" => 10,
               "protocol_version" => 9,
               "role" => "primary"
             })
  end

  test "client_hello refuses a missing or malformed version with the Realtime reasons" do
    assert {:ok, %{type: "client_hello", payload: %{"protocol_version" => 1}}} =
             decode(%{"type" => "client_hello", "protocol_version" => 1})

    assert {:error, :missing_protocol_version} = decode(%{"type" => "client_hello"})

    assert {:error, :invalid_protocol_version} =
             decode(%{"type" => "client_hello", "protocol_version" => "1"})
  end

  # M75 D14: the hellos carry the primary epoch, each optional: a client that
  # has seen none sends none, and a home that has none announces none.
  test "the hellos carry an optional positive primary epoch" do
    assert {:ok, %{payload: %{"primary_epoch" => 3}}} =
             decode(%{"type" => "client_hello", "protocol_version" => 4, "primary_epoch" => 3})

    for bad <- [0, -1, "3", 3.5] do
      assert {:error, {:invalid_field, "primary_epoch"}} =
               decode(%{
                 "type" => "client_hello",
                 "protocol_version" => 4,
                 "primary_epoch" => bad
               }),
             inspect(bad)
    end

    hello = %{"min_version" => 7, "max_version" => 10, "role" => "primary"}

    assert {:ok, line} =
             Protocol.encode_server_event("server_hello", Map.put(hello, "primary_epoch", 2))

    assert %{"primary_epoch" => 2} = Jason.decode!(line)
    assert {:ok, _line} = Protocol.encode_server_event("server_hello", hello)

    for bad <- [0, "2", 2.5] do
      assert {:error, {:invalid_field, "primary_epoch"}} =
               Protocol.encode_server_event("server_hello", Map.put(hello, "primary_epoch", bad)),
             inspect(bad)
    end
  end

  # A Fermix app names the block types it draws that are sent by name
  # (`client_hello.draws`), read by the phone's rule: the hello is refused
  # only for a `draws` that is not a list, and what the engine reads of one is
  # `ReplyBlocks.hello_draws/1`, so a later app that names more keeps its chat.
  test "client_hello takes an optional list of the block types it draws" do
    for draws <- [[], ["choices", "email_drafts"], ["Choices", 7, nil, "maps"]] do
      assert {:ok, %{payload: %{"draws" => ^draws}}} =
               decode(%{"type" => "client_hello", "protocol_version" => 8, "draws" => draws}),
             inspect(draws)
    end

    for bad <- ["choices", %{"choices" => true}, 7, nil] do
      assert {:error, {:invalid_field, "draws"}} =
               decode(%{"type" => "client_hello", "protocol_version" => 8, "draws" => bad}),
             inspect(bad)
    end
  end

  # Version 7: a message may name files. The codec decodes it on every
  # version; the connection judges whether this connection may send one.
  test "a message keeps the mobile shape, and one naming files decodes for the connection" do
    msg = %{
      "type" => "msg",
      "client_msg_id" => "c-1",
      "profile_id" => "main",
      "text" => "hello",
      "attach_ids" => []
    }

    assert {:ok, %{type: "msg", payload: payload}} = decode(msg)
    refute Map.has_key?(payload, "type")

    assert {:error, {:missing_field, "attach_ids"}} = decode(Map.delete(msg, "attach_ids"))
    assert {:error, {:missing_field, "content"}} = decode(%{msg | "text" => "  "})

    assert {:ok, %{payload: %{"attach_ids" => ["attach-1"], "text" => ""}}} =
             decode(%{msg | "attach_ids" => ["attach-1"], "text" => ""})

    assert {:error, {:invalid_field, "attach_ids"}} = decode(%{msg | "attach_ids" => [""]})
  end

  test "history_pull takes exactly one cursor" do
    base = %{"type" => "history_pull", "profile_id" => "main", "limit" => 50}

    assert {:ok, _event} = decode(Map.put(base, "after_seq", 0))
    assert {:ok, _event} = decode(Map.put(base, "before_seq", 12))
    assert {:error, {:missing_field, "after_seq"}} = decode(base)
    assert {:error, {:invalid_field, "before_seq"}} = decode(Map.put(base, "before_seq", 0))

    assert {:error, {:invalid_field, "before_seq"}} =
             decode(base |> Map.put("after_seq", 0) |> Map.put("before_seq", 3))

    assert {:error, {:invalid_field, "limit"}} =
             decode(base |> Map.put("after_seq", 0) |> Map.put("limit", 201))
  end

  test "history_search bounds its query and page" do
    base = %{"type" => "history_search", "profile_id" => "main", "query" => "plan", "limit" => 20}

    assert {:ok, _event} = decode(base)
    assert {:ok, _event} = decode(Map.put(base, "before_seq", 40))
    assert {:error, {:invalid_field, "query"}} = decode(%{base | "query" => ""})

    assert {:error, {:invalid_field, "query"}} =
             decode(%{base | "query" => String.duplicate("é", 257)})

    assert {:ok, _event} = decode(%{base | "query" => String.duplicate("é", 256)})
    assert {:error, {:invalid_field, "limit"}} = decode(%{base | "limit" => 51})
    assert {:error, {:invalid_field, "before_seq"}} = decode(Map.put(base, "before_seq", 0))
  end

  test "cancel names the request whose turn it stops, and read_state its profile" do
    assert {:ok, _event} =
             decode(%{"type" => "cancel", "profile_id" => "main", "client_msg_id" => "mac-1"})

    assert {:error, {:missing_field, "profile_id"}} = decode(%{"type" => "cancel"})

    assert {:error, {:missing_field, "client_msg_id"}} =
             decode(%{"type" => "cancel", "profile_id" => "main"})

    assert {:ok, _event} =
             decode(%{"type" => "read_state", "profile_id" => "main", "read_up_to_seq" => 4})
  end

  # M56 §4.6, §6: a version 2 cancel may name a task that outlived its call
  # by its three ids instead of a request.
  test "cancel may name a detached voice task by its call, task and revision" do
    task_ref = %{
      "call_uuid" => "3f2b8c1e-5a4d-4e6f-9b8a-7c6d5e4f3a2b",
      "task_id" => "dg_1",
      "revision" => 2
    }

    base = %{"type" => "cancel", "profile_id" => "main", "client_msg_id" => "mac-9"}

    assert {:ok, %{payload: %{"task_ref" => ^task_ref}}} =
             decode(Map.put(base, "task_ref", task_ref))

    for bad <- [
          "dg_1",
          Map.delete(task_ref, "call_uuid"),
          %{task_ref | "call_uuid" => "not-a-uuid"},
          %{task_ref | "task_id" => ""},
          %{task_ref | "revision" => 0},
          %{task_ref | "revision" => "2"},
          Map.put(task_ref, "turn_id", "turn-1")
        ] do
      assert {:error, {:invalid_field, "task_ref"}} = decode(Map.put(base, "task_ref", bad)),
             "accepted task_ref #{inspect(bad)}"
    end
  end

  test "malformed and unknown lines fail loudly" do
    assert {:error, :invalid_json} = Protocol.decode_client_event("{")
    assert {:error, :invalid_event} = Protocol.decode_client_event("[1]")
    assert {:error, :missing_type} = Protocol.decode_client_event(~s({"text":"hi"}))
    assert {:error, {:unknown_event, "ping"}} = decode(%{"type" => "ping"})
  end

  test "the encoder writes one newline-terminated object with its type" do
    assert {:ok, line} =
             Protocol.encode_server_event("server_hello", %{
               min_version: 7,
               max_version: 10,
               role: "primary"
             })

    assert String.ends_with?(line, "\n")

    assert Jason.decode!(line) == %{
             "type" => "server_hello",
             "min_version" => 7,
             "max_version" => 10,
             "role" => "primary"
           }

    assert {:error, {:invalid_field, "version_range"}} =
             Protocol.encode_server_event("server_hello", %{
               min_version: 6,
               max_version: 10,
               role: "primary"
             })
  end

  # M75: the engine names its role on every hello, so a desktop app never
  # compares a device-role engine's epoch against the primary's.
  test "server_hello names the engine's role, primary or device" do
    hello = %{"min_version" => 7, "max_version" => 10}

    for role <- ~w(primary device) do
      assert {:ok, line} =
               Protocol.encode_server_event("server_hello", Map.put(hello, "role", role))

      assert %{"role" => ^role} = Jason.decode!(line)
    end

    assert {:error, {:missing_field, "role"}} =
             Protocol.encode_server_event("server_hello", hello)

    for bad <- ["owner", "", :primary, 1] do
      assert {:error, {:invalid_field, "role"}} =
               Protocol.encode_server_event("server_hello", Map.put(hello, "role", bad)),
             inspect(bad)
    end
  end

  test "the encoder refuses explicit nulls, a written type and unknown events" do
    assert {:error, {:null_field, "detail"}} =
             Protocol.encode_server_event("tool_event", %{
               "turn_id" => "t",
               "tool" => "shell",
               "phase" => "stop",
               "detail" => nil
             })

    assert {:error, {:reserved_field, "type"}} =
             Protocol.encode_server_event("error", %{"type" => "x", "reason" => "r"})

    assert {:error, {:unknown_event, "pong"}} = Protocol.encode_server_event("pong", %{})
  end

  test "history pages and search results carry their cursors" do
    assert {:ok, _line} =
             Protocol.encode_server_event("history_page", %{
               "profile_id" => "main",
               "messages" => [],
               "history_head_seq" => 0,
               "next_after_seq" => 0
             })

    assert {:error, {:missing_field, "history_head_seq"}} =
             Protocol.encode_server_event("history_page", %{
               "profile_id" => "main",
               "messages" => []
             })

    assert {:ok, _line} =
             Protocol.encode_server_event("search_results", %{
               "profile_id" => "main",
               "query" => "plan",
               "hits" => [],
               "next_before_seq" => 9
             })

    assert {:error, {:invalid_field, "next_before_seq"}} =
             Protocol.encode_server_event("search_results", %{
               "profile_id" => "main",
               "query" => "plan",
               "hits" => [],
               "next_before_seq" => 0
             })
  end

  test "a row announces one timeline row, with the sender's id only on a user's" do
    row = %{
      "profile_id" => "main",
      "server_seq" => 12,
      "role" => "user",
      "text" => "What is on my calendar today?",
      "ts" => "2026-09-25T09:00:00Z",
      "media_refs" => []
    }

    assert {:ok, _line} = Protocol.encode_server_event("row", row)

    assert {:ok, _line} =
             Protocol.encode_server_event("row", Map.put(row, "client_msg_id", "mac-1"))

    assert {:ok, _line} = Protocol.encode_server_event("row", %{row | "text" => ""})

    assert {:error, {:invalid_field, "client_msg_id"}} =
             Protocol.encode_server_event("row", Map.put(row, "client_msg_id", ""))

    assert {:error, {:invalid_field, "server_seq"}} =
             Protocol.encode_server_event("row", %{row | "server_seq" => 0})

    assert {:error, {:missing_field, "ts"}} =
             Protocol.encode_server_event("row", Map.delete(row, "ts"))
  end

  # M56 §6: the Mac's row carries a history message's kind and metadata, as
  # the phone's always has.
  test "a row may carry its kind and metadata" do
    row = %{
      "profile_id" => "main",
      "server_seq" => 15,
      "role" => "assistant",
      "text" => "It is at https://x.test/form.",
      "ts" => "2026-10-03T10:00:00Z",
      "kind" => "text",
      "metadata" => %{"call" => shared_call()},
      "media_refs" => []
    }

    assert {:ok, _line} = Protocol.encode_server_event("row", row)

    assert {:error, {:invalid_field, "kind"}} =
             Protocol.encode_server_event("row", %{row | "kind" => ""})

    assert {:error, {:invalid_field, "metadata"}} =
             Protocol.encode_server_event("row", %{row | "metadata" => "call"})
  end

  # A reply that only repeats how an approval card ended names that card, on
  # its row and on its text_done; a client may hide it where it shows the card.
  test "a row and a text_done may name the approval card they only echo" do
    row = %{
      "profile_id" => "main",
      "server_seq" => 30,
      "role" => "assistant",
      "text" => "Denied.",
      "ts" => "2026-12-05T10:00:00Z",
      "media_refs" => []
    }

    done = %{"turn_id" => "turn-phone-9", "server_seq" => 30, "text" => "Denied."}
    approval_id = "sandbox-xHy6A_WbNEWYP5UKOiIcpqbO_pF53WF6iO29_F_UJAQ"

    for {type, payload} <- [{"row", row}, {"text_done", done}] do
      assert {:ok, _line} = Protocol.encode_server_event(type, payload)

      assert {:ok, _line} =
               Protocol.encode_server_event(
                 type,
                 Map.put(payload, "echoes_approval", approval_id)
               )

      for bad <- ["", 7] do
        assert {:error, {:invalid_field, "echoes_approval"}} =
                 Protocol.encode_server_event(type, Map.put(payload, "echoes_approval", bad)),
               "#{type} accepted echoes_approval #{inspect(bad)}"
      end

      # Absent is absent: the encoder refuses a null before any field's check.
      assert {:error, {:null_field, "echoes_approval"}} =
               Protocol.encode_server_event(type, Map.put(payload, "echoes_approval", nil))
    end
  end

  # M66: a row carries the history message's media refs, always, and its link
  # previews only when it has one, at most four.
  test "a row always carries its media refs, and its link previews only when it has one" do
    preview = %{"url" => "https://shop.test/lamp", "site" => "Shop", "title" => "Lamp"}

    row = %{
      "profile_id" => "main",
      "server_seq" => 21,
      "role" => "user",
      "text" => "",
      "ts" => "2026-10-03T10:00:00Z",
      "kind" => "media",
      "media_refs" => [
        %{"ref" => ref(), "kind" => "audio", "mime" => "audio/ogg", "size_bytes" => 48_213}
      ]
    }

    assert {:ok, _line} = Protocol.encode_server_event("row", row)

    assert {:ok, _line} =
             Protocol.encode_server_event("row", Map.put(row, "link_previews", [preview]))

    assert {:error, {:missing_field, "media_refs"}} =
             Protocol.encode_server_event("row", Map.delete(row, "media_refs"))

    assert {:error, {:invalid_field, "media_refs"}} =
             Protocol.encode_server_event("row", %{row | "media_refs" => %{}})

    for bad <- [[], List.duplicate(preview, 5), ["https://shop.test/lamp"], preview] do
      assert {:error, {:invalid_field, "link_previews"}} =
               Protocol.encode_server_event("row", Map.put(row, "link_previews", bad)),
             "accepted link_previews #{inspect(bad)}"
    end
  end

  test "media_fetch and media_release name a profile and a ref of 64 lowercase hex digits" do
    for type <- ~w(media_fetch media_release) do
      event = %{"type" => type, "profile_id" => "main", "ref" => ref()}

      assert {:ok, %{type: ^type, payload: %{"ref" => _ref}}} = decode(event)
      assert {:error, {:missing_field, "ref"}} = decode(Map.delete(event, "ref"))
      assert {:error, {:missing_field, "profile_id"}} = decode(Map.delete(event, "profile_id"))

      for bad <- [String.upcase(ref()), String.slice(ref(), 1..63), "../etc/passwd", 7] do
        assert {:error, {:invalid_field, "ref"}} = decode(%{event | "ref" => bad}),
               "#{type} accepted ref #{inspect(bad)}"
      end
    end
  end

  test "media_path grants an absolute file whose digest is its ref" do
    grant = %{
      "ref" => ref(),
      "path" => "/Users/me/.fermix/companion/media/#{ref()}.ogg",
      "kind" => "audio",
      "mime" => "audio/ogg",
      "size_bytes" => 48_213,
      "sha256" => ref()
    }

    assert {:ok, _line} = Protocol.encode_server_event("media_path", grant)

    assert {:error, {:invalid_field, "path"}} =
             Protocol.encode_server_event("media_path", %{grant | "path" => "media/x.ogg"})

    assert {:error, {:invalid_field, "sha256"}} =
             Protocol.encode_server_event("media_path", %{
               grant
               | "sha256" => String.duplicate("b", 64)
             })

    assert {:error, {:invalid_field, "size_bytes"}} =
             Protocol.encode_server_event("media_path", %{grant | "size_bytes" => -1})

    assert {:error, {:missing_field, "mime"}} =
             Protocol.encode_server_event("media_path", Map.delete(grant, "mime"))
  end

  test "media_missing names its ref, row_updated its row, and an error may name a ref" do
    assert {:ok, _line} = Protocol.encode_server_event("media_missing", %{"ref" => ref()})

    assert {:error, {:invalid_field, "ref"}} =
             Protocol.encode_server_event("media_missing", %{"ref" => "photo"})

    assert {:ok, line} =
             Protocol.encode_server_event("row_updated", %{profile_id: "main", server_seq: 21})

    assert Jason.decode!(line) == %{
             "type" => "row_updated",
             "profile_id" => "main",
             "server_seq" => 21
           }

    assert {:error, {:invalid_field, "server_seq"}} =
             Protocol.encode_server_event("row_updated", %{profile_id: "main", server_seq: 0})

    failed = %{"reason" => "request_failed", "message" => ":enospc", "ref" => ref()}
    assert {:ok, _line} = Protocol.encode_server_event("error", failed)

    assert {:error, {:invalid_field, "ref"}} =
             Protocol.encode_server_event("error", %{failed | "ref" => ""})
  end

  # Version 7: the owner's files, handed over by path in the inbox the hello
  # names, and the slash commands every hello carries.
  describe "files and the command palette (version 7)" do
    test "attach_file names the file by an id that is a file name, never a path" do
      assert {:ok, %{type: "attach_file", payload: payload}} = decode(attach_file())
      assert payload == Map.delete(attach_file(), "type")

      assert {:ok, _event} = decode(Map.delete(attach_file(), "name"))
      assert {:ok, _event} = decode(%{attach_file() | "attach_id" => String.duplicate("a", 64)})

      for field <- ~w(attach_id kind mime size_bytes sha256) do
        assert {:error, {:missing_field, ^field}} = decode(Map.delete(attach_file(), field))
      end

      for {field, bad} <- [
            {"attach_id", "../photo"},
            {"attach_id", "inbox/photo"},
            {"attach_id", String.duplicate("a", 65)},
            {"attach_id", ""},
            {"attach_id", "photo.jpg"},
            {"kind", "picture"},
            {"kind", ""},
            {"mime", ""},
            {"mime", String.duplicate("m", 256)},
            {"size_bytes", -1},
            {"size_bytes", "12"},
            {"sha256", String.upcase(ref())},
            {"sha256", "abc"},
            {"name", ""},
            {"name", String.duplicate("é", 128)}
          ] do
        assert {:error, {:invalid_field, ^field}} = decode(Map.put(attach_file(), field, bad)),
               "#{field} #{inspect(bad)}"
      end

      for kind <- Protocol.attach_kinds() do
        assert {:ok, _event} = decode(%{attach_file() | "kind" => kind})
      end

      assert Protocol.attach_kinds() == ~w(image animation video audio voice document file)
      assert Protocol.max_attach_field_bytes() == 255
    end

    test "attach_status says the file is present, and an error may name the attach id" do
      status = %{"attach_id" => "mac-att-1", "status" => "present"}
      assert {:ok, line} = Protocol.encode_server_event("attach_status", status)
      assert Jason.decode!(line) == Map.put(status, "type", "attach_status")

      for bad <- [%{status | "status" => "upload"}, %{status | "attach_id" => "a/b"}] do
        assert {:error, {:invalid_field, _field}} =
                 Protocol.encode_server_event("attach_status", bad)
      end

      refused = %{
        "reason" => "request_failed",
        "message" => "This file is too large: Fermix takes files of up to 20 MB.",
        "attach_id" => "mac-att-1"
      }

      assert {:ok, _line} = Protocol.encode_server_event("error", refused)

      assert {:error, {:invalid_field, "attach_id"}} =
               Protocol.encode_server_event("error", %{refused | "attach_id" => "../x"})
    end

    test "server_hello may carry the command palette and the inbox, each in its own shape" do
      hello = %{"min_version" => 7, "max_version" => 10, "role" => "primary"}
      command = %{"name" => "new", "aliases" => ["clear"], "description" => "Start afresh."}
      offer = %{"dir" => "/Users/me/.fermix/companion/inbox", "max_bytes" => 20_971_520}
      full = Map.merge(hello, %{"commands" => [command], "attachments" => offer})

      assert {:ok, line} = Protocol.encode_server_event("server_hello", full)
      assert Jason.decode!(line) == Map.put(full, "type", "server_hello")
      assert {:ok, _line} = Protocol.encode_server_event("server_hello", hello)

      assert {:ok, _line} =
               Protocol.encode_server_event("server_hello", %{full | "commands" => []})

      for bad <- [
            %{},
            [%{command | "aliases" => [""]}],
            [Map.delete(command, "description")],
            [%{command | "name" => ""}],
            [Map.put(command, "usage", "/new")]
          ] do
        assert {:error, {:invalid_field, "commands"}} =
                 Protocol.encode_server_event("server_hello", %{full | "commands" => bad}),
               inspect(bad)
      end

      for bad <- [
            %{offer | "dir" => "companion/inbox"},
            %{offer | "max_bytes" => 0},
            Map.delete(offer, "max_bytes"),
            Map.put(offer, "kinds", ["image"]),
            "/Users/me/.fermix/companion/inbox"
          ] do
        assert {:error, {:invalid_field, "attachments"}} =
                 Protocol.encode_server_event("server_hello", %{full | "attachments" => bad}),
               inspect(bad)
      end
    end

    test "only an attach id the wire takes is one" do
      assert Protocol.attach_id?("mac-att_7F3a9c")
      refute Protocol.attach_id?("mac att")
      refute Protocol.attach_id?(".")
      refute Protocol.attach_id?(nil)
    end
  end

  # M60 app surface §3.7 (D28): a proposal's card, its end, and the owner's answer.
  describe "proposals (version 4)" do
    test "proposal_answer names the proposal and a decision, confirm, deny or always_allow" do
      answer = %{
        "type" => "proposal_answer",
        "client_msg_id" => "mac-9",
        "profile_id" => "main",
        "proposal_id" => "cpr_1",
        "decision" => "confirm"
      }

      assert {:ok, %{type: "proposal_answer"}} = decode(answer)
      assert {:ok, _event} = decode(%{answer | "decision" => "deny"})
      assert {:ok, _event} = decode(%{answer | "decision" => "always_allow"})
      assert {:error, {:invalid_field, "decision"}} = decode(%{answer | "decision" => "maybe"})
      assert {:error, {:invalid_field, "proposal_id"}} = decode(%{answer | "proposal_id" => ""})
      assert {:error, {:missing_field, "decision"}} = decode(Map.delete(answer, "decision"))
    end

    test "a proposal carries its card whole, with no null anywhere in it" do
      assert {:ok, line} =
               Protocol.encode_server_event("proposal", %{
                 profile_id: "main",
                 proposal: proposal_card()
               })

      assert %{"type" => "proposal", "proposal" => %{"proposal_id" => "cpr_1"}} =
               Jason.decode!(line)

      for drift <- [
            Map.delete(proposal_card(), "summary"),
            Map.put(proposal_card(), "watcher", nil),
            put_in(proposal_card(), ["outside", "cue"], nil),
            Map.put(proposal_card(), "state", "pending"),
            put_in(proposal_card(), ["outside", "args_text"], String.duplicate("x", 3_501)),
            Map.delete(proposal_card(), "task"),
            "not a card"
          ] do
        assert {:error, {:invalid_field, "proposal"}} =
                 Protocol.validate_server_payload("proposal", %{
                   "profile_id" => "main",
                   "proposal" => drift
                 }),
               "accepted #{inspect(drift)}"
      end
    end

    # M60_WATCHER_CODING_RUNS.md §6.3: the compact card's lines, additive.
    test "a mandate's card may carry each argument and the filter's reason" do
      compact =
        proposal_card()
        |> put_in(["outside", "args"], [%{"name" => "title", "value" => "Phoenix 2.0"}])
        |> put_in(["outside", "reason"], "a release")

      assert :ok = validate_card(compact)
      assert Protocol.server_payload_version("proposal", %{"proposal" => compact}) == 4

      for drift <- [
            put_in(compact, ["outside", "args"], [%{"name" => "", "value" => "x"}]),
            put_in(compact, ["outside", "args"], [%{"name" => "title", "value" => 2}]),
            put_in(compact, ["outside", "reason"], "")
          ] do
        assert {:error, {:invalid_field, "proposal"}} = validate_card(drift)
      end
    end

    # M60_WATCHER_CODING_RUNS.md §6.2: version 5's follow-up card names the
    # follow-up in place of a mandate's call, and never carries arguments.
    test "a follow-up's card is version 5's, names the follow-up and carries no call" do
      assert :ok = validate_card(follow_up_card())

      assert :ok =
               validate_card(put_in(follow_up_card(), ["follow_up", "offers_always_allow"], true))

      assert Protocol.server_payload_version("proposal", %{"proposal" => follow_up_card()}) == 5
      assert Protocol.server_payload_version("proposal_resolved", %{}) == 4

      for drift <- [
            Map.put(follow_up_card(), "mandate", "release-issues"),
            Map.put(follow_up_card(), "tool", "shell"),
            put_in(follow_up_card(), ["outside", "args_text"], "{}"),
            put_in(follow_up_card(), ["follow_up", "asks"], "maybe"),
            put_in(follow_up_card(), ["follow_up", "tools"], [""]),
            put_in(follow_up_card(), ["follow_up", "asks"], "automatic"),
            put_in(follow_up_card(), ["follow_up", "daily_cap"], 5),
            put_in(follow_up_card(), ["follow_up", "set_off_by"], "x-feed"),
            put_in(follow_up_card(), ["follow_up", "offers_always_allow"], "yes"),
            Map.update!(follow_up_card(), "follow_up", &Map.delete(&1, "instructions"))
          ] do
        assert {:error, {:invalid_field, "proposal"}} = validate_card(drift),
               "accepted #{inspect(drift)}"
      end
    end

    test "proposal_resolved names the proposal, its state and Fermix's sentence" do
      resolved = %{
        "profile_id" => "main",
        "proposal_id" => "cpr_1",
        "state" => "confirmed",
        "result_status" => "ok",
        "sentence" => "Confirmed. github_create_issue ran.",
        "result_text" => ~s({"number":42})
      }

      assert {:ok, _line} = Protocol.encode_server_event("proposal_resolved", resolved)

      minimal = Map.drop(resolved, ["result_status", "result_text"])
      assert :ok = Protocol.validate_server_payload("proposal_resolved", minimal)

      for {field, value} <- [
            {"state", "waiting"},
            {"result_status", "fine"},
            {"sentence", ""},
            {"result_text", String.duplicate("x", 2_001)}
          ] do
        assert {:error, {:invalid_field, ^field}} =
                 Protocol.validate_server_payload(
                   "proposal_resolved",
                   Map.put(resolved, field, value)
                 )
      end
    end
  end

  describe "validate_call_metadata/1" do
    test "a result shown in the chat names the call, the event and its task" do
      assert :ok = Protocol.validate_call_metadata(shared_call())
    end

    test "every key of the design's call map is accepted with its type" do
      done =
        Map.merge(shared_call(), %{"event" => "task_done", "state" => "timed_out"})

      assert :ok = Protocol.validate_call_metadata(ended_call())
      assert :ok = Protocol.validate_call_metadata(%{shared_call() | "event" => "task_running"})
      assert :ok = Protocol.validate_call_metadata(done)
    end

    # M56 §4.2: the call's one row when it ends names its engine, its length,
    # its bill's accounting and what became of its gist; the cost is absent
    # when it is unknown.
    test "a call's ended row names its engine, length, accounting and gist" do
      for gist_status <- ~w(written failed none) do
        assert :ok =
                 Protocol.validate_call_metadata(%{ended_call() | "gist_status" => gist_status})
      end

      assert :ok = Protocol.validate_call_metadata(Map.delete(ended_call(), "voice_cost_cents"))

      for key <- ~w(engine duration_s accounting gist_status) do
        assert {:error, {:missing_field, "call." <> ^key}} =
                 Protocol.validate_call_metadata(Map.delete(ended_call(), key))
      end
    end

    test "the call and the event are required, and the event is one of four" do
      assert {:error, {:missing_field, "call.uuid"}} =
               Protocol.validate_call_metadata(Map.delete(shared_call(), "uuid"))

      assert {:error, {:missing_field, "call.event"}} =
               Protocol.validate_call_metadata(Map.delete(shared_call(), "event"))

      assert {:error, {:invalid_field, "call.event"}} =
               Protocol.validate_call_metadata(%{shared_call() | "event" => "spoken"})

      assert {:error, {:invalid_field, "call.uuid"}} =
               Protocol.validate_call_metadata(%{shared_call() | "uuid" => "call-7"})
    end

    test "a task's event names the task and its revision; a task's end names its state" do
      assert {:error, {:missing_field, "call.task_id"}} =
               Protocol.validate_call_metadata(Map.delete(shared_call(), "task_id"))

      assert {:error, {:missing_field, "call.revision"}} =
               Protocol.validate_call_metadata(Map.delete(shared_call(), "revision"))

      assert {:error, {:missing_field, "call.state"}} =
               Protocol.validate_call_metadata(%{shared_call() | "event" => "task_done"})
    end

    test "each field is refused in a shape other than its own" do
      for {key, value} <- [
            {"task_id", ""},
            {"revision", 0},
            {"state", "running"},
            {"duration_s", -1},
            {"voice_cost_cents", "0.5"},
            {"accounting", "running"},
            {"engine", ""},
            {"gist_status", "pending"}
          ] do
        assert {:error, {:invalid_field, "call." <> ^key}} =
                 Protocol.validate_call_metadata(Map.put(shared_call(), key, value))
      end
    end

    test "a key the call map does not have is refused, and so is anything not a map" do
      assert {:error, {:unknown_field, "call.text"}} =
               Protocol.validate_call_metadata(Map.put(shared_call(), "text", "hi"))

      assert {:error, {:invalid_field, "call"}} = Protocol.validate_call_metadata(nil)
    end
  end

  # PROTOCOL.md, *Where a message came from*: a scheduled job's or a cue's
  # message names its source by kind and name, and nothing else.
  describe "validate_answered_approval/1" do
    @answer %{
      "approval_id" => "sandbox-1",
      "kind" => "sandbox",
      "text" => "Allow /tmp/echo?",
      "outcome" => "approved"
    }

    test "takes a card with how it ended, its detail and Always allow when it has them" do
      assert :ok = Protocol.validate_answered_approval(@answer)

      for outcome <- ~w(approved denied expired),
          do: assert(:ok = Protocol.validate_answered_approval(%{@answer | "outcome" => outcome}))

      full = Map.merge(@answer, %{"detail" => "cat notes.txt", "always" => true})
      assert :ok = Protocol.validate_answered_approval(full)
    end

    test "refuses a missing or wrong field, one it does not know, and what is no map" do
      for key <- Map.keys(@answer) do
        assert {:error, _reason} = Protocol.validate_answered_approval(Map.delete(@answer, key))
        assert {:error, _reason} = Protocol.validate_answered_approval(Map.put(@answer, key, ""))
      end

      for {key, bad} <- [{"outcome", "maybe"}, {"always", false}, {"always", nil}, {"detail", ""}] do
        assert {:error, {:invalid_field, ^key}} =
                 Protocol.validate_answered_approval(Map.put(@answer, key, bad))
      end

      assert {:error, {:unknown_field, "answers_approval.token"}} =
               Protocol.validate_answered_approval(Map.put(@answer, "token", "TOK"))

      assert {:error, {:invalid_field, "answers_approval"}} =
               Protocol.validate_answered_approval("approved")
    end
  end

  describe "validate_origin_metadata/1" do
    test "a job's message names the job and a cue's the watcher" do
      assert :ok =
               Protocol.validate_origin_metadata(%{"kind" => "job", "name" => "Morning briefing"})

      assert :ok = Protocol.validate_origin_metadata(%{"kind" => "cue", "name" => "codex-limits"})
    end

    test "both keys are required, the kind is one of two and the name is never empty" do
      origin = %{"kind" => "cue", "name" => "codex-limits"}

      for key <- ~w(kind name) do
        assert {:error, {:missing_field, "origin." <> ^key}} =
                 Protocol.validate_origin_metadata(Map.delete(origin, key))
      end

      for {key, value} <- [{"kind", "reminder"}, {"kind", :cue}, {"name", ""}, {"name", 7}] do
        assert {:error, {:invalid_field, "origin." <> ^key}} =
                 Protocol.validate_origin_metadata(Map.put(origin, key, value))
      end
    end

    test "a key the origin does not have is refused, and so is anything not a map" do
      assert {:error, {:unknown_field, "origin.id"}} =
               Protocol.validate_origin_metadata(%{"kind" => "job", "name" => "a", "id" => "j1"})

      assert {:error, {:invalid_field, "origin"}} = Protocol.validate_origin_metadata(nil)
    end
  end

  defp ended_call do
    %{
      "uuid" => "3f2b8c1e-5a4d-4e6f-9b8a-7c6d5e4f3a2b",
      "event" => "ended",
      "engine" => "openai_live",
      "duration_s" => 360,
      "voice_cost_cents" => 30.125,
      "accounting" => "complete",
      "gist_status" => "written"
    }
  end

  defp shared_call do
    %{
      "uuid" => "3f2b8c1e-5a4d-4e6f-9b8a-7c6d5e4f3a2b",
      "event" => "shared",
      "task_id" => "dg_01H9",
      "revision" => 1
    }
  end

  test "payload validation is available to another envelope without the type key" do
    assert :ok =
             Protocol.validate_server_payload("accepted", %{
               "client_msg_id" => "c",
               "duplicate" => true,
               "server_seq" => 3
             })

    assert {:error, {:missing_field, "duplicate"}} =
             Protocol.validate_server_payload("accepted", %{"client_msg_id" => "c"})

    assert {:error, {:unknown_event, "hello"}} = Protocol.validate_client_payload("hello", %{})
  end

  defp proposal_card do
    %{
      "proposal_id" => "cpr_1",
      "state" => "waiting",
      "mandate" => "release-issues",
      "tool" => "github_create_issue",
      "task" => %{"job_id" => "release_issues", "name" => "release issues"},
      "watcher" => "release-watch",
      "source_ref" => "eng-blogs",
      "created_at" => "2026-10-10T12:00:00Z",
      "expires_at" => "2026-10-10T12:30:00Z",
      "received_at" => "2026-10-10T11:59:00Z",
      "status_sentence" => "Waiting for your answer; it runs only if you confirm.",
      "summary" => "A task wants to run github_create_issue under your mandate release-issues.",
      "outside" => %{
        "args_text" => "{\n  \"title\": \"Phoenix 2.0\"\n}",
        "cue" => %{"type" => "release", "subject" => "phoenix", "text" => "Phoenix 2.0 is out."}
      }
    }
  end

  defp follow_up_card do
    %{
      "proposal_id" => "cft_1",
      "state" => "waiting",
      "task" => %{"job_id" => "codex_review", "name" => "Codex review"},
      "watcher" => "codex-limits",
      "source_ref" => "x-feed",
      "created_at" => "2026-10-30T12:00:00Z",
      "expires_at" => "2026-10-30T12:30:00Z",
      "status_sentence" => "Waiting for your answer; it runs only if you confirm.",
      "summary" => "Watcher codex-limits wants to run its follow-up \"Codex review\".",
      "outside" => %{
        "reason" => "the post says usage limits reset",
        "cue" => %{"subject" => "@limits", "text" => "Usage limits have been reset."}
      },
      "follow_up" => %{
        "asks" => "run",
        "name" => "Codex review",
        "instructions" => "Review the last day's commits on dev.",
        "tools" => ["coding_run"],
        "reports_to" => "Telegram (owner-1)"
      }
    }
  end

  defp validate_card(card),
    do:
      Protocol.validate_server_payload("proposal", %{"profile_id" => "main", "proposal" => card})

  defp decode(map), do: map |> Jason.encode!() |> Protocol.decode_client_event()

  defp attach_file do
    %{
      "type" => "attach_file",
      "attach_id" => "mac-att-7f3a9c",
      "kind" => "image",
      "mime" => "image/jpeg",
      "size_bytes" => 183_204,
      "sha256" => ref(),
      "name" => "IMG_0412.jpg"
    }
  end

  defp ref, do: "9879f6d3c9efefe8c4f4aabe9d3269762264be52794e96f62ab8ffa53b7fadec"
end
