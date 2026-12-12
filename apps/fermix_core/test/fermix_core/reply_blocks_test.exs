defmodule FermixCore.ReplyBlocksTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixCore.ReplyBlocks
  alias FermixTestSupport.WireSchema

  @schema_path Application.app_dir(:fermix_core, "priv/companion/protocol.schema.json")
  @chat {"companion", "main", :root}
  @other {"telegram", "42", :root}
  @minute_ms 60_000

  # A place as `PlaceSearch.Brave` normalizes it (M31 §10.2), every field set.
  defp record(n, overrides \\ %{}) do
    Map.merge(
      %{
        name: "Cafe #{n}",
        canonical_url: "https://cafe#{n}.example/",
        source_url: "https://search.brave.com/local/place/#{n}",
        description: "A quiet room with long tables.",
        location: %{latitude: 40.7233, longitude: -74.003},
        address: "#{n} Example St, New York",
        opening_hours: %{current_day: "Thursday 07:00-19:00", days: ["Friday 07:00-19:00"]},
        contact: %{telephone: "+1 555 0100", email: "hi@cafe.example"},
        rating: %{value: 4.6, best: 5, count: 321},
        price_range: "$$",
        distance: %{value: 0.4, units: "km"},
        categories: ["coffee_shop"],
        cuisines: ["coffee"],
        media: [
          %{
            kind: "thumbnail",
            url: "https://imgs.example/#{n}.jpg",
            source_url: "https://search.brave.com/local/place/#{n}"
          }
        ]
      },
      overrides
    )
  end

  defp holder(now \\ 0) do
    clock = start_supervised!({Agent, fn -> now end})
    server = start_supervised!({ReplyBlocks, name: nil, clock: fn -> Agent.get(clock, & &1) end})
    {server, clock}
  end

  defp advance_to(clock, ms), do: Agent.update(clock, fn _now -> ms end)

  defp names([%{"type" => "places", "places" => places}]), do: Enum.map(places, & &1["name"])
  defp names([]), do: []

  # A draft as an `email_drafts` block carries it, `words` the engine's.
  defp draft(n, words) do
    %{
      "draft_id" => "dr_0a1b2c3d4#{n}",
      "from" => %{"plugin" => "gmail", "name" => "Gmail", "address" => "me@example.com"},
      "to" => ["anna@example.com"],
      "subject" => "Lunch #{n}",
      "body" => "Hi Anna,\nLunch?",
      "text" => words
    }
  end

  defp drafts_block(drafts), do: %{"type" => "email_drafts", "drafts" => drafts}

  # The text a row with drafts is stored with: its sentence, then each
  # draft's words, the sentence left out when it is empty.
  defp stored(sentence, drafts) do
    words = Enum.map_join(drafts, "\n\n", & &1["text"])
    if sentence == "", do: words, else: sentence <> "\n\n" <> words
  end

  defp done(text, blocks),
    do: %{"turn_id" => "t", "server_seq" => 9, "text" => text, "blocks" => blocks}

  describe "the holder" do
    test "keeps a conversation's places in order and forgets them once taken" do
      {server, _clock} = holder()

      :ok = ReplyBlocks.put_places(server, @chat, [record(1), record(2)])
      :ok = ReplyBlocks.put_places(server, @chat, [record(3)])
      :ok = ReplyBlocks.put_places(server, @other, [record(9)])

      assert Enum.map(ReplyBlocks.take(server, @chat), & &1.name) == [
               "Cafe 1",
               "Cafe 2",
               "Cafe 3"
             ]

      assert ReplyBlocks.take(server, @chat) == []
      assert [%{name: "Cafe 9"}] = ReplyBlocks.take(server, @other)
    end

    # M85 §07: the lists a list tool read or changed are kept beside the places,
    # in the order the tools touched them, and taken with them.
    test "keeps the lists a tool touched beside the places, and builds a block of each" do
      {server, _clock} = holder()
      touch = %{list_id: "ck_3m9q2x7d1a", title: "Fermix", rows: ["ci_7k2m9d0q4a"]}

      :ok = ReplyBlocks.put_places(server, @chat, [record(1)])
      :ok = ReplyBlocks.put_checklists(server, @chat, [touch])

      assert [%{name: "Cafe 1"}, {:checklist, ^touch}] = records = ReplyBlocks.take(server, @chat)

      assert [%{"type" => "places"}, %{"type" => "checklists", "lists" => [list]}] =
               ReplyBlocks.build("[Cafe 1](https://cafe1.example/)", records)

      assert list == %{
               "list_id" => "ck_3m9q2x7d1a",
               "title" => "Fermix",
               "rows" => ["ci_7k2m9d0q4a"]
             }
    end

    test "a conversation keeps its newest records, never more than the bound" do
      {server, _clock} = holder()
      bound = ReplyBlocks.max_records()

      :ok = ReplyBlocks.put_places(server, @chat, Enum.map(1..(bound - 5), &record/1))
      :ok = ReplyBlocks.put_places(server, @chat, Enum.map((bound - 4)..(bound + 7), &record/1))

      taken = ReplyBlocks.take(server, @chat)
      assert length(taken) == bound
      assert hd(taken).name == "Cafe 8"
      assert List.last(taken).name == "Cafe #{bound + 7}"
    end

    test "a record expires once the window has passed since it was put" do
      {server, clock} = holder(1_000)
      window = ReplyBlocks.ttl_ms()

      :ok = ReplyBlocks.put_places(server, @chat, [record(1)])
      advance_to(clock, 1_000 + @minute_ms)
      :ok = ReplyBlocks.put_places(server, @chat, [record(2)])

      advance_to(clock, 1_000 + window - 1)
      assert [%{name: "Cafe 1"}, %{name: "Cafe 2"}] = ReplyBlocks.take(server, @chat)

      :ok = ReplyBlocks.put_places(server, @chat, [record(3)])
      advance_to(clock, 1_000 + 2 * window - 1)
      assert ReplyBlocks.take(server, @chat) == []
    end

    test "a conversation that never takes holds nothing past the window" do
      {server, clock} = holder()

      :ok = ReplyBlocks.put_places(server, @other, [record(1)])
      advance_to(clock, ReplyBlocks.ttl_ms())
      :ok = ReplyBlocks.put_places(server, @chat, [record(2)])

      assert Map.keys(:sys.get_state(server).conversations) == [@chat]
    end
  end

  # M89 C3: a trip's lookups put a record each, up to 40 a call, so the bound
  # on places must never evict the lists the turn touched.
  describe "the bound on places" do
    test "keeps the lists a tool touched outside it, in the order they were put" do
      {server, _clock} = holder()
      bound = ReplyBlocks.max_records()
      touch = %{list_id: "ck_3m9q2x7d1a", title: "Fermix", rows: []}

      :ok = ReplyBlocks.put_places(server, @chat, [record(0)])
      :ok = ReplyBlocks.put_checklists(server, @chat, [touch])
      :ok = ReplyBlocks.put_places(server, @chat, Enum.map(1..(bound + 9), &record/1))

      taken = ReplyBlocks.take(server, @chat)
      assert [{:checklist, ^touch} | places] = taken
      assert length(places) == bound
      assert hd(places).name == "Cafe 10"
      assert List.last(places).name == "Cafe #{bound + 9}"

      assert [%{"type" => "checklists", "lists" => [%{"list_id" => "ck_3m9q2x7d1a"}]}] =
               ReplyBlocks.checklists(taken)
    end

    test "the touches have a bound of their own, newest kept" do
      {server, _clock} = holder()
      bound = ReplyBlocks.max_touches()
      touches = Enum.map(1..(bound + 3), &%{list_id: "ck_#{&1}", title: "List #{&1}", rows: []})

      :ok = ReplyBlocks.put_places(server, @chat, [record(1)])
      :ok = ReplyBlocks.put_checklists(server, @chat, touches)

      assert [%{name: "Cafe 1"} | kept] = ReplyBlocks.take(server, @chat)
      assert length(kept) == bound
      assert hd(kept) == {:checklist, Enum.at(touches, 3)}
      assert List.last(kept) == {:checklist, List.last(touches)}
    end
  end

  # M89 C2: a link a search returned is a place the owner can choose a turn
  # later, so the link form reads an index of places that `take/2` leaves.
  describe "the place index the link form reads" do
    test "finds a place by either link, compared as a block compares them, after a take" do
      {server, _clock} = holder()

      :ok = ReplyBlocks.put_places(server, @chat, [record(1), record(2)])
      assert length(ReplyBlocks.take(server, @chat)) == 2

      assert {:ok, %{name: "Cafe 1"}} =
               ReplyBlocks.place_by_url(server, @chat, "HTTPS://Cafe1.Example#menu")

      assert {:ok, %{name: "Cafe 2"}} =
               ReplyBlocks.place_by_url(server, @chat, "https://search.brave.com/local/place/2/")

      assert ReplyBlocks.place_by_url(server, @chat, "https://cafe9.example/") == :error
      assert ReplyBlocks.place_by_url(server, @other, "https://cafe1.example/") == :error
      assert ReplyBlocks.place_by_url(server, @chat, "not a link") == :error
    end

    test "the newer search names a link two searches returned" do
      {server, _clock} = holder()

      :ok = ReplyBlocks.put_places(server, @chat, [record(1)])
      :ok = ReplyBlocks.put_places(server, @chat, [record(1, %{name: "Cafe One"})])

      assert {:ok, %{name: "Cafe One"}} =
               ReplyBlocks.place_by_url(server, @chat, "https://cafe1.example/")
    end

    test "holds only places: a touch or an event is never found by a link" do
      {server, _clock} = holder()
      touch = %{list_id: "ck_3m9q2x7d1a", title: "Fermix", rows: []}

      :ok = ReplyBlocks.put_checklists(server, @chat, [touch])

      :ok =
        ReplyBlocks.put_events(server, @chat, [%{"event_id" => "ev_1", "date" => "2027-05-09"}])

      assert ReplyBlocks.place_by_url(server, @chat, "https://cafe1.example/") == :error
      assert :sys.get_state(server).places == %{}
    end

    test "forgets a place once the window has passed since it was put" do
      {server, clock} = holder(1_000)
      window = ReplyBlocks.ttl_ms()

      :ok = ReplyBlocks.put_places(server, @chat, [record(1)])
      advance_to(clock, 1_000 + window - 1)
      assert {:ok, _place} = ReplyBlocks.place_by_url(server, @chat, "https://cafe1.example/")

      advance_to(clock, 1_000 + window)
      assert ReplyBlocks.place_by_url(server, @chat, "https://cafe1.example/") == :error
      assert :sys.get_state(server).places == %{}
    end

    test "keeps a conversation's newest places, never more than the bound" do
      {server, _clock} = holder()
      bound = ReplyBlocks.max_indexed()

      :ok = ReplyBlocks.put_places(server, @chat, Enum.map(1..(bound + 2), &record/1))

      assert ReplyBlocks.place_by_url(server, @chat, "https://cafe2.example/") == :error
      assert {:ok, _place} = ReplyBlocks.place_by_url(server, @chat, "https://cafe3.example/")
      assert length(:sys.get_state(server).places[@chat]) == bound
    end

    # M89 §04 promises a link a lookup offered resolves for 30 minutes: a trip
    # made over several calls offers in one call and applies two calls later,
    # with a full call of 40 lookups and the searches between in the way.
    test "two calls of 40 lookups and four searches between keep the first call's links" do
      {server, _clock} = holder()

      :ok = ReplyBlocks.put_places(server, @chat, Enum.map(1..40, &record/1))

      for search <- 0..3 do
        :ok =
          ReplyBlocks.put_places(server, @chat, Enum.map(1..10, &record(100 + 10 * search + &1)))
      end

      :ok = ReplyBlocks.put_places(server, @chat, Enum.map(201..240, &record/1))

      for n <- [1, 40] do
        assert {:ok, %{name: name}} =
                 ReplyBlocks.place_by_url(server, @chat, "https://cafe#{n}.example/")

        assert name == "Cafe #{n}"
      end
    end
  end

  # Each kind a reply draws is bounded on its own (the places, the events,
  # the lists' touches and the trips'), so no kind evicts another and a turn's
  # own changes are never lost to a long agenda read in the same turn.
  describe "each kind's own bound" do
    defp agenda_card(n, overrides \\ %{}) do
      Map.merge(
        %{
          "event_id" => "evt_agenda#{String.pad_leading(Integer.to_string(n), 9, "0")}",
          "title" => "Agenda #{n}",
          "kind" => "event",
          "date" => Date.to_iso8601(Date.add(~D[2027-01-01], n)),
          "timezone" => "America/New_York",
          "status" => "active",
          "when" => "Some day"
        },
        overrides
      )
    end

    defp block_types(blocks), do: Enum.map(blocks, & &1["type"])

    test "a long agenda evicts no place, no touch and none of the turn's changes" do
      {server, _clock} = holder()
      stored = agenda_card(90, %{"change" => "stored"})
      list = %{list_id: "ck_3m9q2x7d1a", title: "Errands", rows: ["ci_7k2m9d0q4a"]}
      trip = %{trip_id: "tr_1q8m2x7v1d", title: "Varonne", rows: ["ti_3d8f1q6z2x"]}

      :ok = ReplyBlocks.put_places(server, @chat, [record(1)])
      :ok = ReplyBlocks.put_events(server, @chat, [stored])
      :ok = ReplyBlocks.put_checklists(server, @chat, [list])
      :ok = ReplyBlocks.put_trips(server, @chat, [trip])
      :ok = ReplyBlocks.put_events(server, @chat, Enum.map(1..60, &agenda_card/1))
      :ok = ReplyBlocks.put_events(server, @chat, Enum.map(61..85, &agenda_card/1))

      blocks =
        ReplyBlocks.build("[Cafe 1](https://cafe1.example/)", ReplyBlocks.take(server, @chat))

      assert block_types(blocks) == ["places", "checklists", "events", "trips"]

      [%{"events" => events}] = Enum.filter(blocks, &(&1["type"] == "events"))
      assert length(events) == ReplyBlocks.max_events()
      assert hd(events) == stored
      assert Enum.map(tl(events), & &1["title"]) == Enum.map(1..7, &"Agenda #{&1}")
    end

    test "an event is kept once, and a conversation holds no more listed ones than a block draws" do
      {server, _clock} = holder()

      :ok = ReplyBlocks.put_events(server, @chat, Enum.map(1..100, &agenda_card/1))
      :ok = ReplyBlocks.put_events(server, @chat, Enum.map(1..100, &agenda_card/1))
      assert length(:sys.get_state(server).conversations[@chat]) == ReplyBlocks.max_events()

      # An event listed past the eight a block draws, and then changed, is
      # carried first as changed, the earliest listed ones after it.
      :ok = ReplyBlocks.put_events(server, @chat, [agenda_card(70, %{"change" => "changed"})])

      assert [%{"events" => [changed | listed]}] =
               server |> ReplyBlocks.take(@chat) |> ReplyBlocks.events()

      assert changed == agenda_card(70, %{"change" => "changed"})
      assert Enum.map(listed, & &1["title"]) == Enum.map(1..7, &"Agenda #{&1}")
    end

    test "a change listed again later keeps its change and its place among the changes" do
      {server, _clock} = holder()

      :ok = ReplyBlocks.put_events(server, @chat, [agenda_card(5, %{"change" => "stored"})])
      :ok = ReplyBlocks.put_events(server, @chat, [agenda_card(3, %{"change" => "cancelled"})])
      :ok = ReplyBlocks.put_events(server, @chat, Enum.map(1..40, &agenda_card/1))

      assert [%{"events" => [first, second | _listed]}] =
               server |> ReplyBlocks.take(@chat) |> ReplyBlocks.events()

      assert {first["title"], first["change"]} == {"Agenda 5", "stored"}
      assert {second["title"], second["change"]} == {"Agenda 3", "cancelled"}
    end

    test "the lists' touches and the trips' are bounded apart: a flood of one keeps the other" do
      {server, _clock} = holder()
      bound = ReplyBlocks.max_touches()
      list = %{list_id: "ck_3m9q2x7d1a", title: "Errands", rows: []}
      trip = %{trip_id: "tr_1q8m2x7v1d", title: "Varonne", rows: []}

      :ok = ReplyBlocks.put_checklists(server, @chat, [list])

      :ok =
        ReplyBlocks.put_trips(
          server,
          @chat,
          Enum.map(1..(bound + 3), &%{trip_id: "tr_#{&1}", title: "Trip #{&1}", rows: []})
        )

      assert [{:checklist, ^list} | trips] = ReplyBlocks.take(server, @chat)
      assert length(trips) == bound
      assert hd(trips) == {:trip, %{trip_id: "tr_4", title: "Trip 4", rows: []}}

      :ok = ReplyBlocks.put_trips(server, @chat, [trip])

      :ok =
        ReplyBlocks.put_checklists(
          server,
          @chat,
          Enum.map(1..(bound + 3), &%{list_id: "ck_#{&1}", title: "List #{&1}", rows: []})
        )

      assert [{:trip, ^trip} | lists] = ReplyBlocks.take(server, @chat)
      assert length(lists) == bound
    end
  end

  describe "building a reply's block" do
    test "keeps the places the text links, as the wire carries them" do
      text =
        "Two quiet ones: **[Cafe 1](https://cafe1.example/)** has long tables, and " <>
          "Cafe 2 (https://search.brave.com/local/place/2) opens early."

      assert [%{"type" => "places", "places" => [first, second]}] =
               ReplyBlocks.build(text, [record(1), record(2), record(3)])

      assert first == %{
               "name" => "Cafe 1",
               "canonical_url" => "https://cafe1.example/",
               "source_url" => "https://search.brave.com/local/place/1",
               "location" => %{"latitude" => 40.7233, "longitude" => -74.003},
               "address" => "1 Example St, New York",
               "rating" => %{"value" => 4.6, "best" => 5, "count" => 321},
               "price_range" => "$$",
               "categories" => ["coffee_shop"],
               "opening_hours" => %{"current_day" => "Thursday 07:00-19:00"},
               "distance" => %{"value" => 0.4, "units" => "km"}
             }

      assert second["name"] == "Cafe 2"
    end

    test "compares scheme and host in lower case, without fragment or trailing slash" do
      records = [record(1), record(2, %{canonical_url: "https://cafe2.example/menu/"})]

      text = "[One](HTTPS://Cafe1.Example#hours) and [Two](https://CAFE2.example/menu)."
      assert names(ReplyBlocks.build(text, records)) == ["Cafe 1", "Cafe 2"]

      # The path, the query and the scheme still tell pages apart.
      for other <-
            ~w(https://cafe2.example/Menu https://cafe2.example/menu?x=1 http://cafe1.example/) do
        assert ReplyBlocks.build("See #{other}", records) == [], "#{other} matched"
      end
    end

    test "places come in the order the text first links them, once each" do
      text =
        "Start at https://cafe3.example/, then [Cafe 1](https://cafe1.example/) " <>
          "([its page](https://search.brave.com/local/place/1)), then https://cafe3.example."

      assert names(ReplyBlocks.build(text, Enum.map(1..3, &record/1))) == ["Cafe 3", "Cafe 1"]
    end

    test "a block holds at most ten places" do
      records = Enum.map(1..12, &record(&1, %{location: %{latitude: &1, longitude: &1}}))
      text = Enum.map_join(1..12, "\n", &"- [Cafe #{&1}](https://cafe#{&1}.example/)")

      assert names(ReplyBlocks.build(text, records)) == Enum.map(1..10, &"Cafe #{&1}")
    end

    test "a place with no usable coordinates stays a link and takes no slot" do
      records = [
        record(1, %{location: nil}) |> Map.delete(:location),
        record(2, %{location: %{latitude: 95.0, longitude: 10.0}}),
        record(3, %{location: %{latitude: "40.7", longitude: "-74.0"}})
        | Enum.map(4..14, &record(&1, %{location: %{latitude: 1, longitude: &1}}))
      ]

      text = Enum.map_join(1..14, " ", &"https://cafe#{&1}.example/")

      assert names(ReplyBlocks.build(text, records)) == Enum.map(4..13, &"Cafe #{&1}")
    end

    test "links to pages no record names, or no links at all, make no block" do
      records = [record(1)]

      assert ReplyBlocks.build("No links here, just Cafe 1 by name.", records) == []
      assert ReplyBlocks.build("Read https://news.example/cafes first.", records) == []
      assert ReplyBlocks.build("[Cafe 1](https://cafe1.example/)", []) == []
    end

    test "each fact is carried only as the source gave it" do
      sparse =
        record(1, %{
          rating: %{count: 12},
          distance: %{value: 0.4},
          opening_hours: %{days: ["Friday 07:00-19:00"]},
          categories: Enum.map(1..7, &"kind_#{&1}")
        })
        |> Map.drop([:canonical_url, :address, :price_range])

      [%{"places" => [place]}] =
        ReplyBlocks.build("https://search.brave.com/local/place/1", [sparse])

      assert Map.keys(place) |> Enum.sort() ==
               ~w(categories location name rating source_url)

      assert place["rating"] == %{"count" => 12}
      assert place["categories"] == Enum.map(1..5, &"kind_#{&1}")
    end

    test "the newer search names a page two searches returned" do
      older = record(1, %{distance: %{value: 3.2, units: "km"}})
      newer = record(1, %{distance: %{value: 0.4, units: "km"}})

      [%{"places" => [place]}] = ReplyBlocks.build("https://cafe1.example/", [older, newer])
      assert place["distance"] == %{"value" => 0.4, "units" => "km"}
    end

    test "a built block is what the exported schema describes" do
      schema = @schema_path |> File.read!() |> Jason.decode!()
      text = Enum.map_join(1..3, " ", &"https://cafe#{&1}.example/")
      blocks = ReplyBlocks.build(text, Enum.map(1..3, &record/1))

      assert [_block] = blocks
      assert schema["$defs"]["placesBlock"]["properties"]["places"]["maxItems"] == 10

      for block <- blocks do
        assert WireSchema.errors(block, WireSchema.ref("replyBlock"), schema) == []
      end

      drifted = put_in(hd(blocks), ["places", Access.at(0), "location"], %{"latitude" => 1})
      refute WireSchema.errors(drifted, WireSchema.ref("replyBlock"), schema) == []
    end

    # M72 §14.1: a place Apple Maps found carries its identifier into the block,
    # which a Mac opens Apple's own place card by; its page is Apple's, so the
    # reply links it and the card attaches.
    test "an Apple Maps place carries its identifier, linked by Apple's page" do
      schema = @schema_path |> File.read!() |> Jason.decode!()
      page = "https://maps.apple.com/place?place-id=I15D3EC7F56AE8D5C"

      apple = %{
        name: "Tequila Mama Taqueria",
        canonical_url: "https://tequilamama.com",
        source_url: page,
        apple_place_id: "I15D3EC7F56AE8D5C",
        location: %{latitude: 34.0555026, longitude: -84.0647238},
        address: "340 Town Center Ave, Suwanee, GA 30024, United States",
        contact: %{telephone: "+1 (678) 456-3131"},
        categories: ["restaurant"]
      }

      blocks = ReplyBlocks.build("Try [Tequila Mama](#{page}) for the patio.", [apple, record(1)])

      assert [%{"type" => "places", "places" => [place]}] = blocks

      assert place == %{
               "name" => "Tequila Mama Taqueria",
               "canonical_url" => "https://tequilamama.com",
               "source_url" => page,
               "apple_place_id" => "I15D3EC7F56AE8D5C",
               "location" => %{"latitude" => 34.0555026, "longitude" => -84.0647238},
               "address" => "340 Town Center Ave, Suwanee, GA 30024, United States",
               "categories" => ["restaurant"]
             }

      assert WireSchema.errors(hd(blocks), WireSchema.ref("replyBlock"), schema) == []

      [%{"places" => [brave]}] = ReplyBlocks.build("https://cafe1.example/", [record(1)])
      refute Map.has_key?(brave, "apple_place_id")
    end
  end

  # M85 §07: the lists a turn's list tools read or changed, by id.
  describe "the checklists block" do
    defp touch(n, rows, title \\ nil),
      do: {:checklist, %{list_id: "ck_#{n}m9q2x7d1a", title: title || "List #{n}", rows: rows}}

    test "names each list once, in first-touch order, its newest title and every row it touched" do
      records = [
        touch(1, ["ci_7k2m9d0q4a"]),
        record(1),
        touch(2, []),
        touch(1, ["ci_2x8w1d5h3n", "ci_7k2m9d0q4a"], "Renamed")
      ]

      assert [%{"type" => "checklists", "lists" => [first, second]}] =
               ReplyBlocks.checklists(records)

      assert first == %{
               "list_id" => "ck_1m9q2x7d1a",
               "title" => "Renamed",
               "rows" => ["ci_7k2m9d0q4a", "ci_2x8w1d5h3n"]
             }

      assert second == %{"list_id" => "ck_2m9q2x7d1a", "title" => "List 2", "rows" => []}
    end

    test "names at most eight lists, and none without a touch" do
      lists = for n <- 0..9, do: touch(n, [])
      assert [%{"lists" => kept}] = ReplyBlocks.checklists(lists)
      assert length(kept) == ReplyBlocks.max_checklists()
      assert ReplyBlocks.checklists([record(1)]) == []
    end

    test "a built block is what the exported schema describes" do
      schema = @schema_path |> File.read!() |> Jason.decode!()
      [block] = ReplyBlocks.checklists([touch(1, ["ci_7k2m9d0q4a"]), touch(2, [])])

      assert WireSchema.errors(block, WireSchema.ref("replyBlock"), schema) == []

      drifted = put_in(block, ["lists", Access.at(0), "rows"], ["a row's words"])
      refute WireSchema.errors(drifted, WireSchema.ref("replyBlock"), schema) == []
    end
  end

  # EVENTS_DRAWN_AS_CARDS §04: the events a turn's event tools returned, each
  # once in its last state, the changed ones first, the rest by date.
  describe "the events block" do
    defp card(n, overrides \\ %{}) do
      Map.merge(
        %{
          "event_id" => "evt_#{String.duplicate("a", 15)}#{<<?a + n>>}",
          "title" => "Event #{n}",
          "kind" => "appointment",
          "date" => "2026-12-#{String.pad_leading(Integer.to_string(n), 2, "0")}",
          "timezone" => "America/New_York",
          "status" => "active",
          "when" => "Some day"
        },
        overrides
      )
    end

    defp ids([%{"type" => "events", "events" => events}]), do: Enum.map(events, & &1["title"])

    test "the changed ones first in the order first changed, the rest by date then time" do
      records = [
        {:event, card(5)},
        {:event, card(3, %{"change" => "stored"})},
        {:event, card(2, %{"time" => "18:30"})},
        {:event, card(4, %{"date" => "2026-12-02"})},
        {:event, card(5, %{"change" => "changed"})}
      ]

      assert ids(ReplyBlocks.events(records)) == ["Event 3", "Event 5", "Event 4", "Event 2"]
    end

    test "an event returned twice is carried once, its last state with the turn's latest change" do
      records = [
        {:event, card(1, %{"change" => "stored", "title" => "First"})},
        {:event, card(1, %{"change" => "changed", "title" => "Moved"})},
        {:event, card(1, %{"title" => "Listed after"})}
      ]

      assert [%{"events" => [only]}] = ReplyBlocks.events(records)
      assert %{"title" => "Listed after", "change" => "changed"} = only
    end

    test "carries at most eight, none without an event, and build adds it after the lists" do
      records = for n <- 1..12, do: {:event, card(n)}
      assert [%{"events" => kept}] = ReplyBlocks.events(records)
      assert length(kept) == ReplyBlocks.max_events()
      assert ReplyBlocks.events([record(1)]) == []

      touch = {:checklist, %{list_id: "ck_3m9q2x7d1a", title: "Fermix", rows: []}}

      assert [%{"type" => "places"}, %{"type" => "checklists"}, %{"type" => "events"}] =
               ReplyBlocks.build("https://cafe1.example/", [{:event, card(1)}, touch, record(1)])

      assert [%{"type" => "checklists"}, %{"type" => "events"}] =
               ReplyBlocks.delivered([{:event, card(1)}, touch, record(1)])
    end
  end

  # M89 §06: the trips the turn's trip tools read or changed, as the lists'
  # block names lists: ids and the title, the rows the turn added or changed.
  describe "the trips block" do
    defp trip_touch(n, rows, title \\ nil),
      do: %{trip_id: "tr_#{n}q8m2x7v1d", title: title || "Trip #{n}", rows: rows}

    test "names each trip once, in first-touch order, its newest title and every row it touched" do
      {server, _clock} = holder()

      :ok = ReplyBlocks.put_trips(server, @chat, [trip_touch(1, ["ti_3d8f1q6z2x"])])
      :ok = ReplyBlocks.put_trips(server, @chat, [trip_touch(2, [])])

      :ok =
        ReplyBlocks.put_trips(server, @chat, [
          trip_touch(1, ["ti_9a1b5c7d3e", "ti_3d8f1q6z2x"], "Renamed")
        ])

      assert [%{"type" => "trips", "trips" => [first, second]}] =
               server |> ReplyBlocks.take(@chat) |> ReplyBlocks.trips()

      assert first == %{
               "trip_id" => "tr_1q8m2x7v1d",
               "title" => "Renamed",
               "rows" => ["ti_3d8f1q6z2x", "ti_9a1b5c7d3e"]
             }

      assert second == %{"trip_id" => "tr_2q8m2x7v1d", "title" => "Trip 2", "rows" => []}
    end

    test "names at most four trips, none without a touch, and is kept apart from the places" do
      trips = for n <- 0..5, do: {:trip, trip_touch(n, [])}
      assert [%{"trips" => kept}] = ReplyBlocks.trips(trips)
      assert length(kept) == ReplyBlocks.max_trips()
      assert ReplyBlocks.trips([record(1)]) == []

      {server, _clock} = holder()
      :ok = ReplyBlocks.put_trips(server, @chat, [trip_touch(1, [])])

      :ok =
        ReplyBlocks.put_places(
          server,
          @chat,
          Enum.map(1..(ReplyBlocks.max_records() + 5), &record/1)
        )

      assert [{:trip, %{trip_id: "tr_1q8m2x7v1d"}} | _places] = ReplyBlocks.take(server, @chat)
    end

    test "build adds it after the others, and a job's delivery keeps it" do
      list = {:checklist, %{list_id: "ck_3m9q2x7d1a", title: "Fermix", rows: []}}
      trip = {:trip, trip_touch(1, [])}
      records = [trip, list, record(1)]

      assert [%{"type" => "places"}, %{"type" => "checklists"}, %{"type" => "trips"}] =
               ReplyBlocks.build("https://cafe1.example/", records)

      assert [%{"type" => "checklists"}, %{"type" => "trips"}] = ReplyBlocks.delivered(records)
    end

    test "a built block is what the exported schema describes" do
      schema = @schema_path |> File.read!() |> Jason.decode!()
      [block] = ReplyBlocks.trips([{:trip, trip_touch(4, ["ti_3d8f1q6z2x"])}])

      assert WireSchema.errors(block, WireSchema.ref("replyBlock"), schema) == []

      drifted = put_in(block, ["trips", Access.at(0), "rows"], ["a stop's words"])
      refute WireSchema.errors(drifted, WireSchema.ref("replyBlock"), schema) == []
    end

    test "trips are drawn by a session that pulled their index, from companion 8 and mobile 3" do
      assert ReplyBlocks.drawn_types(:companion, 8, [:lists], []) == [
               "places",
               "checklists",
               "events"
             ]

      assert ReplyBlocks.drawn_types(:companion, 8, [:lists, :trips], []) ==
               ["places", "checklists", "events", "trips"]

      assert ReplyBlocks.drawn_types(:companion, 7, [:trips], []) == ["places"]
      assert ReplyBlocks.drawn_types(:mobile, 3, [:trips], []) == ["places", "events", "trips"]
      assert ReplyBlocks.drawn_types(:mobile, 2, [:trips], []) == ["places"]
      assert "trips" in ReplyBlocks.sent_types(:companion, 8, [])
      refute "trips" in ReplyBlocks.sent_types(:mobile, 2, [])
    end
  end

  # The answers `offer_replies` offered, the turn's newest set, drawn as a
  # phone's chips under a reply that has words.
  describe "the choices block" do
    @mobile_schema_path Application.app_dir(:fermix_core, "priv/mobile/protocol.schema.json")

    test "the holder keeps only the newest set, apart from every other kind" do
      {server, _clock} = holder()

      :ok = ReplyBlocks.put_choices(server, @chat, ["Yes", "No"])
      :ok = ReplyBlocks.put_places(server, @chat, [record(1)])
      :ok = ReplyBlocks.put_choices(server, @chat, ["Thursday", "Friday", "Not now"])
      :ok = ReplyBlocks.put_choices(server, @other, ["Tea", "Coffee"])

      assert ReplyBlocks.take(server, @chat) == [
               record(1),
               {:choices, ["Thursday", "Friday", "Not now"]}
             ]

      assert ReplyBlocks.take(server, @other) == [{:choices, ["Tea", "Coffee"]}]
    end

    test "a set expires with the window like every record" do
      {server, clock} = holder()
      :ok = ReplyBlocks.put_choices(server, @chat, ["Yes", "No"])
      advance_to(clock, ReplyBlocks.ttl_ms())

      assert ReplyBlocks.take(server, @chat) == []
    end

    test "the holder refuses a set the block's rules refuse, and keeps nothing" do
      {server, _clock} = holder()

      for choices <- [["Yes"], ["Yes", "/new"], ["Yes", "YES"], ["Yes", 7]] do
        assert_raise ArgumentError, fn -> ReplyBlocks.put_choices(server, @chat, choices) end
      end

      assert ReplyBlocks.take(server, @chat) == []
    end

    test "build adds it last, from the newest set, after every other block" do
      list = {:checklist, %{list_id: "ck_3m9q2x7d1a", title: "Fermix", rows: []}}
      trip = {:trip, %{trip_id: "tr_1q8m2x7v1d", title: "Trip 1", rows: []}}

      records = [
        {:choices, ["Yes", "No"]},
        trip,
        list,
        record(1),
        {:choices, ["Thursday", "Friday"]}
      ]

      assert [
               %{"type" => "places"},
               %{"type" => "checklists"},
               %{"type" => "trips"},
               %{"type" => "choices", "choices" => ["Thursday", "Friday"]} = block
             ] = ReplyBlocks.build("https://cafe1.example/ Thursday or Friday?", records)

      assert block |> Map.keys() |> Enum.sort() == ["choices", "type"]

      assert ReplyBlocks.build("Thursday or Friday?", [{:choices, ["Thursday", "Friday"]}]) ==
               [block]
    end

    test "a reply with no words carries no chips" do
      records = [{:choices, ["Yes", "No"]}]

      for text <- ["", " ", "\n\n", "\t \u00A0\u2003"] do
        assert ReplyBlocks.build(text, records) == [], inspect(text)
      end
    end

    test "a job's delivery never carries them" do
      list = {:checklist, %{list_id: "ck_3m9q2x7d1a", title: "Fermix", rows: []}}

      assert [%{"type" => "checklists"}] =
               ReplyBlocks.delivered([{:choices, ["Yes", "No"]}, list])

      assert ReplyBlocks.delivered([{:choices, ["Yes", "No"]}]) == []
    end

    test "a chip whose words are an approval card's answer is refused, in any case" do
      for answer <- ["Approve", "deny", "ALWAYS ALLOW", "Always Allow"] do
        assert ReplyBlocks.check_choices(["Sure", answer]) == {:error, {:card_answer, answer}}
      end

      assert ReplyBlocks.check_choices(["Approve it", "Deny all", "Always"]) == :ok
    end

    test "a built block is what both exported schemas describe, with no null in it" do
      chips = ["Book Thursday", "Friday instead", "Not now"]
      [block] = ReplyBlocks.build("Which one?", [{:choices, chips}])

      for path <- [@schema_path, @mobile_schema_path] do
        schema = path |> File.read!() |> Jason.decode!()
        assert WireSchema.errors(block, WireSchema.ref("replyBlock"), schema) == [], path
      end

      refute Jason.encode!(block) =~ "null"
    end
  end

  # The one rule for a character the owner cannot see, which a chip and a
  # draft's address are held to: by category, and by name whatever the
  # category, never by being unassigned.
  describe "a character the owner cannot see" do
    test "is any control, format, private-use or separator character, U+0020 among them" do
      for char <- [
            "\u0000",
            "\t",
            "\n",
            "\u007F",
            "\u0085",
            "\u{00AD}",
            "\u{200B}",
            "\u{200D}",
            "\u{202E}",
            "\u{2064}",
            "\u{2066}",
            "\u{FEFF}",
            "\u{FFF9}",
            "\u{E0001}",
            "\u{E0041}",
            "\u{E000}",
            "\u{F8FF}",
            "\u{F0000}",
            "\u{10FFFD}",
            " ",
            "\u{00A0}",
            "\u{2003}",
            "\u{3000}",
            "\u{2028}",
            "\u{2029}"
          ] do
        assert ReplyBlocks.unseen?("Yes" <> char <> "x"), inspect(char)
        assert ReplyBlocks.unseen?(char), inspect(char)
      end
    end

    test "is each code point named, at both ends of every range, whatever its category" do
      named =
        ~w(034F 115F 1160 17B4 17B5 180B 180E 180F 2065 2800 3164 FE00 FE0F FFA0 FFF0 FFF8
           E0000 E0100 E01EF E0FFF)

      for hex <- named do
        char = <<String.to_integer(hex, 16)::utf8>>
        assert ReplyBlocks.unseen?("Book it" <> char), hex
      end

      assert ReplyBlocks.unseen?("Book it" <> String.duplicate("\u{E0100}", 25))
    end

    test "is no visible character, joining mark or unassigned code point beside the named" do
      neighbours =
        ~w(034E 0350 115E 1161 17B3 17B6 180A 1810 2801 3163 3165 FDFF FE10 FF9F FFA1 FFEF
           E1000)

      for hex <- neighbours do
        char = <<String.to_integer(hex, 16)::utf8>>
        refute ReplyBlocks.unseen?("Book" <> char), hex
      end

      for text <- [
            "Not now",
            "Love it \u{2764}",
            "Sounds good \u{1F44D}",
            "S\u{00ED}, ma\u{00F1}ana",
            "Si\u{0301}, man\u{0303}ana",
            "\u{306F}\u{3044}",
            "\u{0928}\u{092E}\u{0938}\u{094D}\u{0924}\u{0947}",
            "\u{0378}",
            "",
            "anna@example.com"
          ] do
        refute ReplyBlocks.unseen?(String.replace(text, " ", "")), inspect(text)
      end
    end

    test "is asked only of UTF-8 text" do
      assert_raise ArgumentError, fn -> ReplyBlocks.unseen?(<<0xFF, 0xFE>>) end
      assert_raise FunctionClauseError, fn -> ReplyBlocks.unseen?(nil) end
    end
  end

  describe "the email_drafts block" do
    @mobile_schema_path Application.app_dir(:fermix_core, "priv/mobile/protocol.schema.json")

    # A draft as `email_draft` makes it: no address, no cc and no bcc unless given.
    defp bare_draft(n) do
      %{
        "draft_id" => "dr_0a1b2c3d4#{n}",
        "from" => %{"plugin" => "gmail", "name" => "Gmail"},
        "to" => ["anna@example.com"],
        "subject" => "Lunch #{n}",
        "body" => "Hi Anna,\nLunch?",
        "text" => "Email draft from Gmail, not sent\n\n- To: anna@example.com\n\nDraft #{n}"
      }
    end

    test "one rule for a draft: each field refused by the rule it breaks, in order" do
      draft = draft(1, "Email draft from Gmail, not sent")

      hidden = [
        "anna\u{202E}@example.com",
        "anna@exa\u{200B}mple.com",
        "anna@example.com\u{E0041}"
      ]

      assert ReplyBlocks.check_draft(draft) == :ok
      assert ReplyBlocks.check_draft(bare_draft(1)) == :ok

      # A draft made with no mailbox connected has no from, and one whose
      # recipient is not known yet no to: an absent key, never a null.
      for absent <- [["from"], ["to"], ["from", "to"]] do
        assert ReplyBlocks.check_draft(Map.drop(draft, absent)) == :ok, inspect(absent)
      end

      assert ReplyBlocks.check_message(%{"subject" => "Lunch", "body" => "Hi"}) == :ok

      refused =
        [
          {"one", :not_a_draft},
          {%{draft | "draft_id" => "dr_0A1B2C3D4E"}, {:draft_id, :invalid}},
          {Map.delete(draft, "draft_id"), {:draft_id, :invalid}},
          {%{draft | "from" => %{"plugin" => "Gmail", "name" => "Gmail"}}, {:from, :invalid}},
          {%{draft | "from" => %{"plugin" => "gmail", "name" => ""}}, {:from, :invalid}},
          {%{draft | "from" => nil}, {:from, :invalid}},
          {%{draft | "to" => []}, {:to, :count}},
          {%{draft | "to" => nil}, {:to, :count}},
          {Map.put(draft, "cc", []), {:cc, :count}},
          {Map.put(draft, "bcc", nil), {:bcc, :count}},
          {%{draft | "to" => ["anna@example.com", "Anna <anna@example.com>"]},
           {:to, {:address, 2}}},
          {%{draft | "subject" => ""}, {:subject, :empty}},
          {%{draft | "subject" => <<0xFF>>}, {:subject, :not_text}},
          {%{draft | "subject" => "a\nb"}, {:subject, :character}},
          {Map.delete(draft, "body"), {:body, :missing}},
          {%{draft | "body" => String.duplicate("a", 16_385)}, {:body, :too_long}},
          {%{draft | "text" => ""}, {:text, :invalid}},
          {%{draft | "text" => String.duplicate("a", 32_769)}, {:text, :invalid}},
          {%{draft | "text" => "Email\rdraft"}, {:text, :invalid}},
          {Map.put(draft, "note", nil), :null}
        ] ++
          Enum.map(
            [String.duplicate("a", 65), "Gm\nail", "Gm\u0000ail", "Gmail\u2028", "Gm\u2029ail"],
            &{put_in(draft, ["from", "name"], &1), {:from, :invalid}}
          ) ++
          Enum.flat_map(hidden, fn address ->
            [
              {%{draft | "to" => [address]}, {:to, {:address, 1}}},
              {Map.put(draft, "cc", [address]), {:cc, {:address, 1}}},
              {Map.put(draft, "bcc", ["bob@example.com", address]), {:bcc, {:address, 2}}},
              {put_in(draft, ["from", "address"], address), {:from, :invalid}}
            ]
          end)

      for {draft, refusal} <- refused do
        assert ReplyBlocks.check_draft(draft) == {:error, refusal}, inspect(draft)
      end

      for mark <- ["\u{202E}", "\u{200B}", "\u{E0041}", "\u{200C}"] do
        prose = %{
          draft
          | "subject" => "Lunch#{mark} 1",
            "body" => "Hi#{mark} Anna",
            "text" => "Draft#{mark}"
        }

        assert ReplyBlocks.check_draft(prose) == :ok, inspect(mark)
      end

      at_bounds =
        draft
        |> put_in(["from", "name"], String.duplicate("é", 32))
        |> Map.put("text", "Draft\n\t" <> String.duplicate("a", 32_768 - 7))

      assert ReplyBlocks.check_draft(at_bounds) == :ok

      refute Enum.any?(hidden, &ReplyBlocks.address?/1)
      assert ReplyBlocks.address?("anna@example.com")
    end

    # Each put answers the drafts the turn now holds, in the order put, this
    # one last, so the tool reads what the turn holds as a whole; a seal ends
    # the list.
    test "the holder keeps a turn's drafts in order, at most three, apart from every other kind" do
      {server, _clock} = holder()

      assert ReplyBlocks.put_draft(server, @chat, bare_draft(1)) == {:ok, [bare_draft(1)]}
      :ok = ReplyBlocks.put_places(server, @chat, [record(1)])

      assert ReplyBlocks.put_draft(server, @chat, bare_draft(2)) ==
               {:ok, [bare_draft(1), bare_draft(2)]}

      assert ReplyBlocks.put_draft(server, @chat, bare_draft(3)) ==
               {:ok, Enum.map(1..3, &bare_draft/1)}

      assert ReplyBlocks.put_draft(server, @chat, bare_draft(4)) == {:error, :full}
      assert ReplyBlocks.put_draft(server, @other, bare_draft(5)) == {:ok, [bare_draft(5)]}

      drafts = Enum.map(1..3, &bare_draft/1)
      assert ReplyBlocks.seal_drafts(server, @chat) == drafts
      assert ReplyBlocks.take(server, @chat) == [record(1), {:email_drafts, drafts}]
      assert ReplyBlocks.seal_drafts(server, @other) == [bare_draft(5)]
      assert ReplyBlocks.put_draft(server, @other, bare_draft(6)) == {:ok, [bare_draft(6)]}
    end

    # A reply written while the turn runs, a command's answer, takes what it
    # takes, never the turn's loose drafts: they are its seal's alone. What a
    # turn left unsealed (it failed, or was stopped) the next turn's start
    # drops with the rest, so no later seal shows it.
    test "a take leaves the loose drafts to the seal, and a drop forgets them with the rest" do
      {server, _clock} = holder()
      {:ok, [_]} = ReplyBlocks.put_draft(server, @chat, bare_draft(1))
      :ok = ReplyBlocks.put_places(server, @chat, [record(1)])

      assert ReplyBlocks.take(server, @chat) == [record(1)]
      assert ReplyBlocks.take(server, @chat) == []
      assert ReplyBlocks.seal_drafts(server, @chat) == [bare_draft(1)]

      {:ok, [_]} = ReplyBlocks.put_draft(server, @chat, bare_draft(2))
      :ok = ReplyBlocks.put_places(server, @chat, [record(2)])
      {:ok, [_]} = ReplyBlocks.put_draft(server, @other, bare_draft(3))

      assert ReplyBlocks.drop(server, @chat) == :ok
      assert ReplyBlocks.seal_drafts(server, @chat) == []
      assert ReplyBlocks.take(server, @chat) == []

      assert {:ok, %{name: "Cafe 2"}} =
               ReplyBlocks.place_by_url(server, @chat, "https://cafe2.example/")

      assert ReplyBlocks.seal_drafts(server, @other) == [bare_draft(3)]
    end

    test "the holder refuses a draft the block's rule refuses, and keeps nothing" do
      {server, _clock} = holder()

      for draft <- [
            %{bare_draft(1) | "to" => ["Anna <anna@example.com>"]},
            Map.put(bare_draft(1), "cc", nil)
          ] do
        assert_raise ArgumentError, fn -> ReplyBlocks.put_draft(server, @chat, draft) end
      end

      assert ReplyBlocks.take(server, @chat) == []
    end

    test "the holder keeps a draft made with no mailbox and no recipient" do
      {server, _clock} = holder()
      unsent = Map.drop(bare_draft(1), ["from", "to"])

      assert ReplyBlocks.put_draft(server, @chat, unsent) == {:ok, [unsent]}
      assert ReplyBlocks.seal_drafts(server, @chat) == [unsent]
    end

    test "a draft expires with the window like every record" do
      {server, clock} = holder()
      {:ok, [_]} = ReplyBlocks.put_draft(server, @chat, bare_draft(1))
      advance_to(clock, ReplyBlocks.ttl_ms())

      assert ReplyBlocks.seal_drafts(server, @chat) == []
      assert ReplyBlocks.take(server, @chat) == []
    end

    # The turn's words and its reply's block come from the one list the seal
    # hands back, so a draft put after it joins neither.
    test "a seal takes the turn's drafts once: the words and the block are the same drafts" do
      {server, _clock} = holder()
      {:ok, [_]} = ReplyBlocks.put_draft(server, @chat, bare_draft(1))
      {:ok, [_, _]} = ReplyBlocks.put_draft(server, @chat, bare_draft(2))

      sealed = ReplyBlocks.seal_drafts(server, @chat)
      assert sealed == [bare_draft(1), bare_draft(2)]
      text = ReplyBlocks.stored_text("Shall I send them?", sealed)

      {:ok, [_]} = ReplyBlocks.put_draft(server, @chat, bare_draft(3))
      records = ReplyBlocks.take(server, @chat)

      assert [%{"type" => "email_drafts", "drafts" => drafts}] = ReplyBlocks.build(text, records)
      assert drafts == sealed

      assert Enum.map_join(drafts, "\n\n", & &1["text"]) ==
               String.replace_prefix(text, "Shall I send them?\n\n", "")

      done = done(text, [drafts_block(drafts)])

      assert ReplyBlocks.for_session("text_done", done, :mobile, 3, ["email_drafts"]) ==
               %{done | "text" => "Shall I send them?"}
    end

    test "a seal with no drafts keeps nothing, and a turn's sentence is its text" do
      {server, _clock} = holder()
      :ok = ReplyBlocks.put_places(server, @chat, [record(1)])

      assert ReplyBlocks.seal_drafts(server, @chat) == []
      assert ReplyBlocks.stored_text("Here you go.", []) == "Here you go."
      assert ReplyBlocks.take(server, @chat) == [record(1)]
    end

    # A sealed set the reply never took (its delivery failed) is the earlier
    # turn's: the next stamped turn's seal replaces it, with its own drafts or
    # with none, so it never rides a later reply or makes its build mismatch.
    test "a seal replaces the set an earlier turn sealed, with drafts or with none" do
      {server, _clock} = holder()
      {:ok, [_]} = ReplyBlocks.put_draft(server, @chat, bare_draft(1))
      [stale] = ReplyBlocks.seal_drafts(server, @chat)
      :ok = ReplyBlocks.put_places(server, @chat, [record(1)])

      assert ReplyBlocks.seal_drafts(server, @chat) == []
      assert ReplyBlocks.take(server, @chat) == [record(1)]

      {:ok, [_]} = ReplyBlocks.put_draft(server, @chat, stale)
      [^stale] = ReplyBlocks.seal_drafts(server, @chat)
      {:ok, [_]} = ReplyBlocks.put_draft(server, @chat, bare_draft(2))
      assert ReplyBlocks.seal_drafts(server, @chat) == [bare_draft(2)]

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          records = ReplyBlocks.take(server, @chat)
          assert records == [{:email_drafts, [bare_draft(2)]}]
          text = ReplyBlocks.stored_text("Send it?", [bare_draft(2)])
          assert [%{"type" => "email_drafts"}] = ReplyBlocks.build(text, records)
        end)

      assert log == ""
    end

    test "the stored text is the sentence, then each draft's words, or the words alone" do
      drafts = [bare_draft(1), bare_draft(2)]
      words = bare_draft(1)["text"] <> "\n\n" <> bare_draft(2)["text"]

      assert ReplyBlocks.stored_text("Send them?", drafts) == "Send them?\n\n" <> words

      for blank <- ["", " ", "\n\n", "\t \u{00A0}"] do
        assert ReplyBlocks.stored_text(blank, drafts) == words, inspect(blank)
      end
    end

    test "build adds it before the chips, after every other block: six at most, one of each" do
      list = {:checklist, %{list_id: "ck_3m9q2x7d1a", title: "Fermix", rows: []}}
      trip = {:trip, %{trip_id: "tr_1q8m2x7v1d", title: "Trip 1", rows: []}}
      event = {:event, card(1)}
      sentence = "https://cafe1.example/ Send it?"
      text = ReplyBlocks.stored_text(sentence, [bare_draft(1)])

      records = [
        {:email_drafts, [bare_draft(9)]},
        {:choices, ["Send it", "Not now"]},
        trip,
        list,
        event,
        record(1),
        {:email_drafts, [bare_draft(1)]},
        {:email_draft, bare_draft(2)}
      ]

      blocks = ReplyBlocks.build(text, records)

      assert Enum.map(blocks, & &1["type"]) ==
               ~w(places checklists events trips email_drafts choices)

      assert length(blocks) == length(ReplyBlocks.types())
      assert Enum.at(blocks, 4) == drafts_block([bare_draft(1)])
    end

    test "a reply that is its drafts alone carries no chips, and reads its links from the sentence" do
      drafts = [
        %{bare_draft(1) | "text" => "Email draft from Gmail, not sent\n\nhttps://cafe1.example/"}
      ]

      records = [{:choices, ["Send it", "Not now"]}, record(1), {:email_drafts, drafts}]

      for sentence <- ["", " ", "\n"] do
        text = ReplyBlocks.stored_text(sentence, drafts)
        assert ReplyBlocks.build(text, records) == [drafts_block(drafts)], inspect(sentence)
      end

      assert [%{"type" => "email_drafts"}, %{"type" => "choices"}] =
               ReplyBlocks.build(ReplyBlocks.stored_text("Send it?", drafts), records)
    end

    test "a text that does not end with the sealed drafts' words is built without them, logged" do
      records = [{:email_drafts, [bare_draft(1)]}, {:choices, ["Yes", "No"]}]

      log =
        capture_log(fn ->
          assert ReplyBlocks.build("Send it?", records) ==
                   [%{"type" => "choices", "choices" => ["Yes", "No"]}]
        end)

      assert log =~ "does not end with its sealed drafts' words"
    end

    test "a job's delivery never carries drafts" do
      assert ReplyBlocks.delivered([
               {:email_drafts, [bare_draft(1)]},
               {:email_draft, bare_draft(2)}
             ]) == []
    end

    test "a built block is what both exported schemas describe, with no null in it" do
      unsent = %{
        "draft_id" => "dr_0a1b2c3d43",
        "subject" => "Broken heater",
        "body" => "Hello,\nThe heater stopped.",
        "text" =>
          "Email draft, not sent\n\n- Subject: Broken heater\n\nHello,\nThe heater stopped."
      }

      drafts = [bare_draft(1), Map.merge(bare_draft(2), %{"cc" => ["bob@example.com"]}), unsent]
      text = ReplyBlocks.stored_text("Three drafts.", drafts)
      [block] = ReplyBlocks.build(text, [{:email_drafts, drafts}])
      assert block == drafts_block(drafts)

      for path <- [@schema_path, @mobile_schema_path] do
        schema = path |> File.read!() |> Jason.decode!()
        assert WireSchema.errors(block, WireSchema.ref("replyBlock"), schema) == [], path
      end

      json = Jason.encode!(block)
      refute json =~ "null"
      refute json =~ ~s("address")
      refute json =~ ~s("bcc")
    end
  end

  # One answer to which block types a session draws and which it is sent: a
  # snapshot type from the version that brought it, a kept kind once pulled.
  # A turn that holds several replies builds them from one take (M72 §8.4):
  # its chips and the drafts it sealed are its last reply's alone, and every
  # other record is each reply's, in order.
  test "a reply before a turn's last is built from every record but its chips and drafts" do
    place = %{"name" => "Cafe 1", "canonical_url" => "https://cafe1.example/"}
    event = {:event, %{"event_id" => "ev_1", "date" => "2026-12-10"}}
    trip = {:trip, %{"trip_id" => "tr_1"}}

    records = [
      place,
      {:choices, ["Send it", "Not now"]},
      event,
      {:email_drafts, [%{"draft_id" => "dr_1"}]},
      trip
    ]

    assert ReplyBlocks.before_last_reply(records) == [place, event, trip]
    assert ReplyBlocks.before_last_reply([]) == []
  end

  describe "which blocks a session draws and is sent" do
    test "events are drawn from companion 8 and mobile 3, lists once their index is pulled" do
      assert ReplyBlocks.drawn_types(:companion, 7, [], []) == ["places"]
      assert ReplyBlocks.drawn_types(:companion, 7, [:lists], []) == ["places", "checklists"]
      assert ReplyBlocks.drawn_types(:companion, 8, [], []) == ["places", "events"]

      assert ReplyBlocks.drawn_types(:companion, 8, [:lists], []) ==
               ["places", "checklists", "events"]

      assert ReplyBlocks.drawn_types(:mobile, 2, [:lists], []) == ["places", "checklists"]
      assert ReplyBlocks.drawn_types(:mobile, 3, [], []) == ["places", "events"]
    end

    test "a session is sent every type it would draw with every kept kind pulled" do
      by_version = ["places", "checklists", "events", "trips"]

      assert ReplyBlocks.sent_types(:companion, 7, []) == ["places", "checklists"]
      assert ReplyBlocks.sent_types(:companion, 8, []) == by_version
      assert ReplyBlocks.sent_types(:mobile, 2, []) == ["places", "checklists"]
      assert ReplyBlocks.sent_types(:mobile, 3, []) == by_version

      for wire <- [:companion, :mobile],
          version <- 1..9,
          pulled <- [[], [:lists]],
          named <- [[], ["choices"], ["choices", "email_drafts"]] do
        drawn = ReplyBlocks.drawn_types(wire, version, pulled, named)
        sent = ReplyBlocks.sent_types(wire, version, named)
        assert drawn -- sent == [], "#{wire} #{version} #{inspect(named)}"
      end
    end

    test "a row leaves with only the blocks its session is sent, and none left is no key" do
      places = %{"type" => "places", "places" => []}
      lists = %{"type" => "checklists", "lists" => []}
      events = %{"type" => "events", "events" => [card(1)]}
      done = %{"turn_id" => "t", "server_seq" => 1, "text" => "x", "blocks" => [places, events]}

      assert ReplyBlocks.for_session("text_done", done, :mobile, 2, [])["blocks"] == [places]
      assert ReplyBlocks.for_session("text_done", done, :mobile, 3, []) == done

      only_events = %{done | "blocks" => [events]}

      refute Map.has_key?(
               ReplyBlocks.for_session("row", only_events, :companion, 7, []),
               "blocks"
             )

      page = %{
        "profile_id" => "main",
        "messages" => [%{"server_seq" => 1, "blocks" => [lists, events]}, %{"server_seq" => 2}]
      }

      assert %{"messages" => [%{"blocks" => [^lists]}, %{"server_seq" => 2}]} =
               ReplyBlocks.for_session("history_page", page, :companion, 7, [])

      assert ReplyBlocks.for_session("accepted", %{"client_msg_id" => "m"}, :mobile, nil, []) ==
               %{"client_msg_id" => "m"}

      assert_raise FunctionClauseError, fn ->
        ReplyBlocks.for_session("text_done", done, :companion, nil, [])
      end
    end
  end

  # The block types added after mobile 3 and companion 8 are sent by name: a
  # session's hello names the ones it draws (a phone's `caps.phone.draws`, a
  # Fermix app's `client_hello.draws`), only such a session is sent them, and
  # the four of today keep their version rule.
  describe "blocks sent by name" do
    test "the types are the four of today, then choices and email_drafts" do
      assert ReplyBlocks.types() == ~w(places checklists events trips choices email_drafts)
    end

    test "a phone that named a type draws it and is sent it from protocol 3 on" do
      assert ReplyBlocks.drawn_types(:mobile, 3, [], ["choices"]) ==
               ["places", "events", "choices"]

      assert ReplyBlocks.sent_types(:mobile, 3, ["email_drafts"]) ==
               ["places", "checklists", "events", "trips", "email_drafts"]

      assert ReplyBlocks.sent_types(:mobile, 3, ["email_drafts", "choices"]) ==
               ReplyBlocks.types()
    end

    # The mobile PROTOCOL.md: a session at protocol 2 is sent only `places`
    # and `checklists`, since a protocol 2 app refuses a row with more.
    test "a phone at protocol 2 is neither sent nor told of a type it named" do
      named = ["choices", "email_drafts"]

      assert ReplyBlocks.drawn_types(:mobile, 2, [:lists], named) == ["places", "checklists"]
      assert ReplyBlocks.sent_types(:mobile, 2, named) == ["places", "checklists"]
      assert ReplyBlocks.drawn_types(:mobile, 1, [:lists], named) == ["places", "checklists"]
    end

    # Companion 8 is the version from which a row on the companion wire may
    # carry more than two blocks, since a companion 7 app refuses one that
    # does: an app session there whose hello named a type is sent it.
    test "an app session that named a type draws it and is sent it from companion 8 on" do
      named = ["choices", "email_drafts"]

      assert ReplyBlocks.drawn_types(:companion, 8, [], ["choices"]) ==
               ["places", "events", "choices"]

      assert ReplyBlocks.sent_types(:companion, 8, ["email_drafts"]) ==
               ["places", "checklists", "events", "trips", "email_drafts"]

      assert ReplyBlocks.sent_types(:companion, 8, named) == ReplyBlocks.types()
      assert ReplyBlocks.sent_types(:companion, 8, []) == ~w(places checklists events trips)
      assert ReplyBlocks.drawn_types(:companion, 7, [:lists], named) == ["places", "checklists"]
      assert ReplyBlocks.sent_types(:companion, 7, named) == ["places", "checklists"]
    end

    test "a type its version rules is never named" do
      assert_raise ArgumentError, fn -> ReplyBlocks.drawn_types(:mobile, 3, [], ["events"]) end
      assert_raise ArgumentError, fn -> ReplyBlocks.sent_types(:mobile, 3, ["maps"]) end
      assert_raise ArgumentError, fn -> ReplyBlocks.sent_types(:companion, 8, ["trips"]) end
    end

    # One reading of a hello's list on both wires: a phone's
    # `caps.phone.draws` and a Fermix app's `client_hello.draws` alike.
    test "a hello's list is read as the names among its first 32 entries, in order" do
      assert ReplyBlocks.max_hello_draws() == 32
      names = for n <- 1..ReplyBlocks.max_hello_draws(), do: "type_#{n}"
      longest = "a" <> String.duplicate("b", 31)

      assert ReplyBlocks.hello_draws(nil) == []
      assert ReplyBlocks.hello_draws([]) == []
      assert ReplyBlocks.hello_draws(["choices", "email_drafts"]) == ["choices", "email_drafts"]
      assert ReplyBlocks.hello_draws(names ++ ["choices"]) == names
      assert ReplyBlocks.hello_draws(Enum.map(1..40, &"type_#{&1}")) == names
      assert ReplyBlocks.hello_draws([longest, longest <> "c"]) == [longest]

      assert ReplyBlocks.hello_draws(["Choices", "_x", "1st", "", "email-drafts", "choices"]) ==
               ["choices"]

      assert ReplyBlocks.hello_draws([7, nil, %{"a" => 1}, ["choices"], "email_drafts"]) ==
               ["email_drafts"]
    end

    # One owner for the stamp a turn's message carries for each type its
    # session draws, which both wires' channels copy off the session.
    test "each type drawn is its stamp on the turn's message, and a request keeps only those" do
      all = %{
        draws_lists: true,
        draws_events: true,
        draws_trips: true,
        draws_choices: true,
        draws_email_drafts: true
      }

      assert ReplyBlocks.draws_stamps(ReplyBlocks.types()) == all
      assert ReplyBlocks.draws_stamps(["places", "choices"]) == %{draws_choices: true}
      assert ReplyBlocks.draws_stamps(["places"]) == %{}

      request = %{payload: %{"draws_trips" => true}, draws_lists: false, draws_choices: true}
      assert ReplyBlocks.draws_stamps_in(request) == %{draws_choices: true}
      assert ReplyBlocks.draws_stamps_in(Map.merge(request, all)) == all
    end

    test "a hello's names are read for the types sent by name alone, in types order, once each" do
      names = ["email_drafts", "maps", "places", "trips", "choices", "email_drafts"]

      assert ReplyBlocks.named_types(names) == ["choices", "email_drafts"]
      assert ReplyBlocks.named_types(~w(places checklists events trips)) == []
      assert ReplyBlocks.named_types([]) == []
    end
  end

  # A draft card changes a row's text by reader: the stored text is the
  # reply's sentence, then each draft's words; a session sent `email_drafts`
  # is sent the sentence, every other one the whole text and no such block.
  describe "a row's text by reader" do
    test "a session that named email_drafts is sent the sentence, every other reader the whole" do
      drafts = [draft(1, "Email to anna@example.com\nSubject: Lunch\n\nHi Anna,\nLunch?")]
      choices = %{"type" => "choices", "choices" => ["Send it", "Not now"]}

      done =
        done(stored("Drafted. Send it from your Gmail?", drafts), [choices, drafts_block(drafts)])

      assert ReplyBlocks.for_session("text_done", done, :mobile, 3, ["choices", "email_drafts"]) ==
               %{done | "text" => "Drafted. Send it from your Gmail?"}

      assert ReplyBlocks.for_session("text_done", done, :mobile, 3, ["choices"]) ==
               %{done | "blocks" => [choices]}

      assert ReplyBlocks.for_session("text_done", done, :companion, 8, ["email_drafts"]) ==
               %{
                 done
                 | "text" => "Drafted. Send it from your Gmail?",
                   "blocks" => [drafts_block(drafts)]
               }

      for {wire, version} <- [mobile: 3, mobile: 2, companion: 8, companion: 7] do
        assert ReplyBlocks.for_session("text_done", done, wire, version, []) ==
                 Map.delete(done, "blocks")
      end
    end

    test "a row's text and a history message's content are cut the same way" do
      drafts = [draft(1, "One"), draft(2, "Two")]
      stored = stored("Two drafts.", drafts)
      row = Map.put(done(stored, [drafts_block(drafts)]), "role", "assistant")

      assert ReplyBlocks.for_session("row", row, :mobile, 3, ["email_drafts"]) ==
               %{row | "text" => "Two drafts."}

      message = %{"server_seq" => 9, "content" => stored, "blocks" => [drafts_block(drafts)]}
      page = %{"profile_id" => "main", "messages" => [message, %{"server_seq" => 10}]}

      assert %{"messages" => [%{"content" => "Two drafts.", "blocks" => [_drafts]}, _thanks]} =
               ReplyBlocks.for_session("history_page", page, :mobile, 3, ["email_drafts"])

      assert %{"messages" => [whole, _thanks]} =
               ReplyBlocks.for_session("history_page", page, :mobile, 3, [])

      assert whole == Map.delete(message, "blocks")
    end

    test "an empty sentence leaves the card alone, and two or three drafts are cut whole" do
      for count <- 1..3, sentence <- ["", "Here they are.", "Two lines\n\nof it."] do
        drafts =
          Enum.map(1..count, &draft(&1, "Draft #{&1}\nTo: anna@example.com\n\nHi Anna,\nLunch?"))

        done = done(stored(sentence, drafts), [drafts_block(drafts)])
        sent = ReplyBlocks.for_session("text_done", done, :mobile, 3, ["email_drafts"])

        assert sent == %{done | "text" => sentence}, "#{count} #{inspect(sentence)}"
      end
    end

    test "a row whose text does not end with its drafts' words is logged and sent whole" do
      choices = %{"type" => "choices", "choices" => ["Send it", "Not now"]}
      drafts = [draft(1, "One"), draft(2, "Two")]

      for text <- ["Drafted.\n\nOne", "Drafted.\n\nTwo\n\nOne", "Drafted. One\n\nTwo", ""] do
        done = done(text, [choices, drafts_block(drafts)])

        log =
          capture_log(fn ->
            sent =
              ReplyBlocks.for_session("text_done", done, :mobile, 3, ["choices", "email_drafts"])

            assert sent == %{done | "blocks" => [choices]}, inspect(text)
          end)

        # The engine's own words alone, never the reply's.
        assert log =~
                 "reply_blocks: row 9's text does not end with its email_drafts block's " <>
                   "words; it is sent whole, without that block"
      end
    end

    test "a malformed drafts block is sent as a mismatch is, never raised on" do
      for drafts <- [[], [%{"draft_id" => "dr_0a1b2c3d4e"}], [%{"text" => 7}], [["One"]], "One"] do
        done = done("Drafted.\n\nOne", [%{"type" => "email_drafts", "drafts" => drafts}])

        log =
          capture_log(fn ->
            sent = ReplyBlocks.for_session("text_done", done, :mobile, 3, ["email_drafts"])
            assert sent == Map.delete(done, "blocks"), inspect(drafts)
          end)

        assert log =~ "email_drafts", inspect(drafts)
      end
    end
  end

  describe "the links a reply's previews are made from" do
    test "a row with drafts previews the links of its sentence alone" do
      drafts = [draft(1, "Draft to anna@example.com\n\nThe menu: https://menu.example/lune")]
      text = stored("Booked [Lune](https://lune.example/) for Thursday.", drafts)

      assert ReplyBlocks.links(text, [drafts_block(drafts)]) == ["https://lune.example/"]
      assert ReplyBlocks.links(text) == ["https://lune.example/", "https://menu.example/lune"]
    end

    test "a row whose text does not end with its drafts' words previews the whole, logged" do
      drafts = [draft(1, "The menu: https://menu.example/lune")]
      text = "Booked https://lune.example/ and https://other.example/"

      log =
        capture_log(fn ->
          assert ReplyBlocks.links(text, [drafts_block(drafts)]) ==
                   ["https://lune.example/", "https://other.example/"]
        end)

      assert log =~ "does not end with its email_drafts block's words"
    end

    test "every link the text names, in order and once each, bold and bare ones read whole" do
      text =
        "**[Guide](https://guide.example/soho)** and <https://news.example/a>, then " <>
          "https://blog.example/post. Again: [Guide](https://guide.example/soho \"title\")."

      assert ReplyBlocks.links(text) ==
               ~w(https://guide.example/soho https://news.example/a https://blog.example/post)

      assert ReplyBlocks.links("no links here") == []
    end

    test "less the pages a block draws, matched as a place's links are" do
      text =
        "[Cafe 1](HTTPS://Cafe1.Example#hours) at https://search.brave.com/local/place/2/, " <>
          "with its [menu](https://cafe1.example/menu) and a [guide](https://guide.example/soho)."

      blocks = ReplyBlocks.build(text, [record(1), record(2)])
      assert names(blocks) == ["Cafe 1", "Cafe 2"]

      assert ReplyBlocks.links(text, blocks) ==
               ~w(https://cafe1.example/menu https://guide.example/soho)
    end
  end
end
