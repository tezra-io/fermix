defmodule FermixCore.Trips.RegistryLookupTest do
  # M89 §04: a trip_edit call's places resolved before its transaction opens,
  # through the Registry against a real store with the place search injected
  # (`context.place_lookup`): words looked up around the day each stop lands
  # in, the trip read first and the call run over it to learn that day; what
  # each lookup came to in the answer, by the stop's number; a link a search
  # returned placing its record, one none returned refusing the call; the
  # lookups' records joining the conversation before the store is asked; and
  # the counts on the edit's event.
  use ExUnit.Case, async: true

  alias FermixCore.Memory.Repo
  alias FermixCore.ReplyBlocks
  alias FermixCore.Trips.Registry
  alias FermixCore.Trips.Waiting
  alias FermixTestSupport.TelemetryCapture

  # Every title, stop, place, address and id here is invented.
  @now ~U[2031-06-02 14:00:00Z]
  @conversation {"telegram", "40017", :root}
  @owner %{
    agent_name: "main",
    conversation_key: @conversation,
    source_trust: :operator,
    computer_use_origin: :interactive,
    chat_type: "private",
    outside_sources: MapSet.new()
  }

  @tower %{latitude: 41.1402, longitude: -8.6113}
  @quay %{latitude: 41.1408, longitude: -8.6142}
  @town "Varonne, Portugal"
  @not_near ~s(No place by that name found near "Varonne, Portugal" or anywhere; check the ) <>
              "place's name, or give its day a near it lies in (a town or city with its " <>
              "region and country)"
  # The line an answer ends with when a place given was not placed.
  @report "Tell the owner which stops were placed, which were offered, each with its link " <>
            "where this answer gives one, and which were not placed and why, as this " <>
            "answer lists them."

  defp place(name, point, id) do
    %{
      name: name,
      location: point,
      address: "#{id} Rua Inventada, Varonne",
      apple_place_id: "I#{id}",
      source_url: "https://maps.apple.com/place?place-id=I#{id}"
    }
  end

  setup do
    unique = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "fermix-trips-lookup-#{unique}.db")
    repo = :"trips_lookup_repo_#{unique}"
    start_supervised!({Repo, name: repo, enabled: true, database_path: db_path}, id: repo)
    holder = start_supervised!(Supervisor.child_spec({ReplyBlocks, name: nil}, id: :holder))

    on_exit(fn ->
      Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], &FermixTestSupport.SafeRm.rm/1)
    end)

    %{repo: repo, holder: holder}
  end

  # A place search that answers each query from `results`, telling the test
  # every request it was asked.
  defp searching(results) do
    test = self()

    fn %{query: query} = request ->
      send(test, {:searched, request})
      Map.fetch!(results, query)
    end
  end

  # A store that hands every request on to the real one and runs `between`
  # once, just before the first edit it is asked: a write that lands between
  # a call's read of its trip and its commit.
  defmodule StoreWithAWriteBetween do
    use GenServer

    def start_link({repo, between}) when is_function(between, 0),
      do: GenServer.start_link(__MODULE__, {repo, between})

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call({:trips, request} = message, _from, {repo, between})
        when elem(request, 0) == :edit and is_function(between, 0) do
      between.()
      {:reply, GenServer.call(repo, message, :infinity), {repo, nil}}
    end

    def handle_call(message, _from, {repo, between}),
      do: {:reply, GenServer.call(repo, message, :infinity), {repo, between}}
  end

  defp found(places), do: {:ok, places, %{backend: "apple_maps"}}

  defp edit(ctx, trip, ops, results) do
    context = Map.put(@owner, :place_lookup, searching(results))

    opts = [
      repo: ctx.repo,
      now: @now,
      reply_blocks: ctx.holder,
      notifier: fn _c -> :ok end,
      placer: fn -> :ok end
    ]

    Registry.edit(%{"trip" => trip, "ops" => ops}, context, opts)
  end

  defp rows!(ctx, trip) do
    assert {:ok, %{rows: rows}} =
             Repo.trips_call({:read_trip, "default", "main", trip}, server: ctx.repo)

    rows
  end

  defp searched do
    receive do
      {:searched, request} -> [request | searched()]
    after
      0 -> []
    end
  end

  test "a stop's words are looked up and placed, and the answer names what it placed", ctx do
    tower = place("Torre de Vale Escuro", @tower, 1)

    assert {:ok, answer} =
             edit(
               ctx,
               "Varonne",
               [
                 %{"op" => "create", "days" => 2, "near" => @town},
                 %{
                   "op" => "add",
                   "text" => "Morning at the tower",
                   "day" => 2,
                   "place" => "Torre de Vale Escuro"
                 }
               ],
               %{"Torre de Vale Escuro" => found([tower])}
             )

    assert answer.text ==
             "Varonne · rev 1 · created; 1 stop added · 2 days, 1 stop · 1 placed\n" <>
               ~s([3] "Morning at the tower": "Torre de Vale Escuro, 1 Rua Inventada, Varonne")

    assert searched() == [
             %{query: "Torre de Vale Escuro", count: 5, anchor: {:location, @town}}
           ]

    assert %{place: place} = Enum.find(rows!(ctx, "Varonne"), &(&1.n == 3))

    assert place == %{
             "name" => "Torre de Vale Escuro",
             "location" => %{"latitude" => 41.1402, "longitude" => -8.6113},
             "address" => "1 Rua Inventada, Varonne",
             "apple_place_id" => "I1",
             "source_url" => "https://maps.apple.com/place?place-id=I1"
           }
  end

  # D11: a near wins over the placed stops, those this call places included.
  test "with a near, every lookup of the call and of a later one searches it", ctx do
    results = %{
      "Torre de Vale Escuro" => found([place("Torre de Vale Escuro", @tower, 1)]),
      "Cais Velho" => found([place("Cais Velho", @quay, 2)])
    }

    {:ok, answer} =
      edit(
        ctx,
        "Varonne",
        [
          %{"op" => "create", "days" => 2, "near" => @town},
          %{"op" => "add", "text" => "Tower", "day" => 1, "place" => "Torre de Vale Escuro"}
        ],
        results
      )

    assert answer.text =~ " · 1 placed"
    assert searched() == [%{query: "Torre de Vale Escuro", count: 5, anchor: {:location, @town}}]

    assert {:ok, _answer} =
             edit(
               ctx,
               "Varonne",
               [%{"op" => "add", "text" => "Quay", "day" => 1, "place" => "Cais Velho"}],
               results
             )

    assert searched() == [%{query: "Cais Velho", count: 5, anchor: {:location, @town}}]
  end

  test "with no near, a stop placed earlier in the call, or already on its day, anchors the next lookup",
       ctx do
    tower = place("Torre de Vale Escuro", @tower, 1)
    :ok = ReplyBlocks.put_places(ctx.holder, @conversation, [tower])

    results = %{
      "Cais Velho" => found([place("Cais Velho", @quay, 2)]),
      "Doca Seca" => found([])
    }

    {:ok, _answer} =
      edit(
        ctx,
        "Varonne",
        [
          %{"op" => "create", "days" => 2},
          %{"op" => "add", "text" => "Tower", "day" => 1, "place" => tower.source_url},
          %{"op" => "add", "text" => "Quay", "after" => 3, "place" => "Cais Velho"}
        ],
        results
      )

    assert [only] = searched()
    assert {:coordinates, 41.1402, -8.6113} = only.anchor
    assert only.radius_meters == 2_000

    # A later call reads the trip first: an edit of a stop on Day 1 is looked
    # up around Day 1's placed stops, and the row it names keeps its number.
    assert {:ok, answer} =
             edit(ctx, "Varonne", [%{"op" => "edit", "n" => 4, "place" => "Doca Seca"}], results)

    assert answer.text =~ ~s|No place found: [4] "Quay" (place unchanged).|
    assert [%{anchor: {:coordinates, _lat, _lon}, radius_meters: radius}] = searched()
    assert radius >= 2_000
    assert %{place: %{"name" => "Cais Velho"}} = Enum.find(rows!(ctx, "Varonne"), &(&1.n == 4))
  end

  # R2#1: a lookup that does not place, for whatever reason, never takes a
  # stop's place away; only an empty place clears it.
  test "an edit whose lookup does not place keeps the stop's place, and the rest of it lands",
       ctx do
    {:ok, _answer} =
      edit(
        ctx,
        "Varonne",
        [
          %{"op" => "create", "near" => @town},
          %{"op" => "add", "text" => "Quay", "day" => 1, "place" => "Cais Velho"}
        ],
        %{"Cais Velho" => found([place("Cais Velho", @quay, 2)])}
      )

    %{place: kept} = Enum.find(rows!(ctx, "Varonne"), &(&1.n == 2))
    assert %{"name" => "Cais Velho"} = kept

    cases = [
      {"Cais Velho, Ribeira", {:error, "rate_limited: slow down", %{}},
       "Not looked up yet, the place search is rate limited; these stops are saved and will " <>
         "be placed if it allows more searches within a week: "},
      {"Doca Seca", found([]), @not_near <> ": "},
      {"Ponte Nova", {:error, "network: unreachable", %{}},
       "Not looked up, the place search failed (network: unreachable): "},
      {"Check in", found([place("Harbour Rooms", @tower, 9)]),
       "Not placed, nearest by another name:\n"}
    ]

    for {{words, result, heading}, i} <- Enum.with_index(cases, 1) do
      time = "1#{i}:00"
      op = %{"op" => "edit", "n" => 2, "time" => time, "place" => words}
      assert {:ok, answer} = edit(ctx, "Varonne", [op], %{words => result})

      assert answer.text =~ heading <> ~s|[2] "Quay" (place unchanged)|, words
      assert %{place: ^kept, time: ^time} = Enum.find(rows!(ctx, "Varonne"), &(&1.n == 2))
    end

    # An edit that gave only the place, and kept it, changes nothing at all.
    {:ok, %{trip: %{rev: rev}}} =
      Repo.trips_call({:read_trip, "default", "main", "Varonne"}, server: ctx.repo)

    only_place = [%{"op" => "edit", "n" => 2, "place" => "Doca Seca"}]
    assert {:ok, answer} = edit(ctx, "Varonne", only_place, %{"Doca Seca" => found([])})

    assert answer.text ==
             "Varonne · rev #{rev} · nothing changed · 1 day, 1 stop · 0 placed\n" <>
               @not_near <> ~s|: [2] "Quay" (place unchanged).\n| <> @report

    assert [%{rows: []}] = answer.touched

    assert {:ok, %{trip: %{rev: ^rev}}} =
             Repo.trips_call({:read_trip, "default", "main", "Varonne"}, server: ctx.repo)

    assert {:ok, _answer} =
             edit(ctx, "Varonne", [%{"op" => "edit", "n" => 2, "place" => ""}], %{})

    assert %{place: nil} = Enum.find(rows!(ctx, "Varonne"), &(&1.n == 2))
  end

  test "another name is offered, saved unplaced, and its link places it in the next call", ctx do
    offered = place("Harbour Rooms", @quay, 9)

    assert {:ok, answer} =
             edit(
               ctx,
               "Varonne",
               [
                 %{"op" => "create", "near" => @town},
                 %{"op" => "add", "text" => "Check in", "day" => 1, "place" => "Check in"}
               ],
               %{"Check in" => found([offered])}
             )

    assert answer.text =~
             "Not placed, nearest by another name:\n" <>
               ~s([2] "Check in": "Harbour Rooms, 9 Rua Inventada, Varonne" · ) <>
               "https://maps.apple.com/place?place-id=I9"

    assert %{place: nil} = Enum.find(rows!(ctx, "Varonne"), &(&1.n == 2))

    # Nothing by the name near the town: the words alone were searched once too.
    assert [%{query: "Check in", anchor: {:location, @town}}, alone] = searched()
    assert alone == %{query: "Check in", count: 5}

    assert {:ok, linked} =
             edit(
               ctx,
               "Varonne",
               [
                 %{
                   "op" => "edit",
                   "n" => 2,
                   "place" => "https://maps.apple.com/place?place-id=I9"
                 }
               ],
               %{}
             )

    assert linked.text =~ ~s([2] "Check in": "Harbour Rooms, 9 Rua Inventada, Varonne")
    assert searched() == []
    assert %{place: %{"name" => "Harbour Rooms"}} = Enum.find(rows!(ctx, "Varonne"), &(&1.n == 2))
  end

  test "a link no search returned refuses the whole call, before any lookup", ctx do
    {:ok, _answer} = edit(ctx, "Varonne", [%{"op" => "create"}], %{})

    assert {:error, reason} =
             edit(
               ctx,
               "Varonne",
               [
                 %{
                   "op" => "add",
                   "text" => "Tower",
                   "day" => 1,
                   "place" => "Torre de Vale Escuro"
                 },
                 %{
                   "op" => "add",
                   "text" => "Elsewhere",
                   "day" => 1,
                   "place" => "https://maps.apple.com/place?place-id=Inever"
                 }
               ],
               %{}
             )

    assert Registry.describe_error(reason) ==
             "No place search in this conversation returned that link; search again or give the " <>
               "place's name. Nothing in this call was changed (op 2)."

    assert searched() == []
    assert [%{kind: :day}] = rows!(ctx, "Varonne")
  end

  test "a call that would need a 41st lookup is refused before any runs", ctx do
    {:ok, _answer} = edit(ctx, "Varonne", [%{"op" => "create"}], %{})

    ops =
      for i <- 1..41,
          do: %{"op" => "add", "text" => "Stop #{i}", "day" => 1, "place" => "Place #{i}"}

    assert {:error, :too_many_lookups} = edit(ctx, "Varonne", ops, %{})

    assert Registry.describe_error(:too_many_lookups) ==
             "One call looks up at most 40 places; split the rest into another call."

    assert searched() == []
  end

  test "a call refused before its lookups spends none; one refused after keeps their records",
       ctx do
    {:ok, _answer} = edit(ctx, "Varonne", [%{"op" => "create"}], %{})
    {:ok, _answer} = edit(ctx, "Ostrel", [%{"op" => "create"}], %{})
    offered = place("Harbour Rooms", @quay, 9)

    assert {:error, {:op_failed, 1, {:no_row, 7}}} =
             edit(ctx, "Varonne", [%{"op" => "edit", "n" => 7, "place" => "Check in"}], %{})

    assert searched() == []

    # The dry run sees one trip, so a title the store refuses is refused there,
    # after the lookups: what they found still joins the conversation.
    assert {:error, {:op_failed, 2, {:title_taken, "Ostrel"}}} =
             edit(
               ctx,
               "Varonne",
               [
                 %{"op" => "add", "text" => "Check in", "day" => 1, "place" => "Check in"},
                 %{"op" => "rename", "text" => "Ostrel"}
               ],
               %{"Check in" => found([offered])}
             )

    assert {:ok, %{name: "Harbour Rooms"}} =
             ReplyBlocks.place_by_url(ctx.holder, @conversation, offered.source_url)
  end

  test "rate limited stops the lookups not started, each named, and the event counts them", ctx do
    session = "main-#{System.unique_integer([:positive])}"
    TelemetryCapture.attach([[:fermix, :trip, :edit]], session_id: session)

    results = %{
      "Torre de Vale Escuro" => found([place("Torre de Vale Escuro", @tower, 1)]),
      "Cais Velho" => {:error, "rate_limited: slow down", %{backend: "brave"}},
      "Doca Seca" => found([]),
      "Ponte Nova" => found([])
    }

    ops =
      [%{"op" => "create", "near" => @town}] ++
        for {text, place} <- [
              {"Tower", "Torre de Vale Escuro"},
              {"Quay", "Cais Velho"},
              {"Dock", "Doca Seca"},
              {"Bridge", "Ponte Nova"}
            ],
            do: %{"op" => "add", "text" => text, "day" => 1, "place" => place}

    context = Map.merge(@owner, %{place_lookup: searching(results), session_id: session})

    opts = [
      repo: ctx.repo,
      now: @now,
      reply_blocks: ctx.holder,
      notifier: fn _c -> :ok end,
      placer: fn -> :ok end
    ]

    assert {:ok, answer} = Registry.edit(%{"trip" => "Varonne", "ops" => ops}, context, opts)
    assert answer.text =~ " · 1 placed\n"

    assert answer.text =~
             "Not looked up yet, the place search is rate limited; these stops are saved and " <>
               "will be placed if it allows more searches within a week: [3] \"Quay\""

    assert_receive {:telemetry, [:fermix, :trip, :edit], measurements, metadata}
    assert %{lookups: lookups, placed: 1, offered: 0, not_looked_up: not_looked_up} = measurements
    assert lookups >= 2 and measurements.not_found + not_looked_up == 3
    assert %{rate_limited: true, backend: nil, outcome: :ok} = metadata
    assert %{stop_reason: :rate_limited, stop_code: nil} = metadata
  end

  # Nothing by the name near the town nor anywhere was looked up and not
  # found: the event counts it so, never as a stop that was not looked up.
  test "a near that finds nothing by the name, nor anywhere, counts as not found", ctx do
    session = "main-#{System.unique_integer([:positive])}"
    TelemetryCapture.attach([[:fermix, :trip, :edit]], session_id: session)

    ops = [
      %{"op" => "create", "near" => @town},
      %{"op" => "add", "text" => "Dock", "day" => 1, "place" => "Doca Seca"}
    ]

    context =
      Map.merge(@owner, %{
        place_lookup: searching(%{"Doca Seca" => found([])}),
        session_id: session
      })

    opts = [
      repo: ctx.repo,
      now: @now,
      reply_blocks: ctx.holder,
      notifier: fn _c -> :ok end,
      placer: fn -> :ok end
    ]

    assert {:ok, answer} = Registry.edit(%{"trip" => "Varonne", "ops" => ops}, context, opts)
    assert answer.text =~ @not_near <> ~s(: [2] "Dock".)

    assert_receive {:telemetry, [:fermix, :trip, :edit], measurements, _metadata}
    assert %{lookups: 1, placed: 0, offered: 0, not_found: 1, not_looked_up: 0} = measurements
  end

  test "a key without place search stops the lookups, and the event says so with its code",
       ctx do
    session = "main-#{System.unique_integer([:positive])}"
    TelemetryCapture.attach([[:fermix, :trip, :edit]], session_id: session)

    refusal =
      {:error, "plan_excludes_place_search: the Brave Search API key's plan does not include it",
       %{backend: "brave", attempt: 1, provider_code: "OPTION_NOT_IN_PLAN"}}

    results = %{"Torre de Vale Escuro" => refusal, "Cais Velho" => found([])}

    ops =
      [%{"op" => "create", "near" => @town}] ++
        for {text, place} <- [{"Tower", "Torre de Vale Escuro"}, {"Quay", "Cais Velho"}],
            do: %{"op" => "add", "text" => text, "day" => 1, "place" => place}

    context = Map.merge(@owner, %{place_lookup: searching(results), session_id: session})

    opts = [
      repo: ctx.repo,
      now: @now,
      reply_blocks: ctx.holder,
      notifier: fn _c -> :ok end,
      placer: fn -> :ok end
    ]

    assert {:ok, _answer} = Registry.edit(%{"trip" => "Varonne", "ops" => ops}, context, opts)

    assert_receive {:telemetry, [:fermix, :trip, :edit], %{lookups: 1, not_looked_up: 2},
                    metadata}

    assert %{
             rate_limited: false,
             stop_reason: :plan_excludes_place_search,
             stop_code: "OPTION_NOT_IN_PLAN"
           } = metadata
  end

  # D10, from a live run: "Plan Saturday in Varonne: the fish market at 8:30"
  # made a trip with nowhere to search, and the fish market was placed in
  # another country. A lookup with no anchor offers, never places.
  describe "near" do
    @far %{
      name: "Atlanta Fish Market",
      location: %{latitude: 33.8404, longitude: -84.3797},
      address: "Pharr Road, Atlanta",
      apple_place_id: "I77",
      source_url: "https://maps.apple.com/place?place-id=I77"
    }

    test "a new trip with no near offers a far same-name place, places nothing, and says to give near",
         ctx do
      session = "main-#{System.unique_integer([:positive])}"
      TelemetryCapture.attach([[:fermix, :trip, :edit]], session_id: session)

      ops = [
        %{"op" => "create", "starts_on" => "2031-06-07"},
        %{
          "op" => "add",
          "text" => "Fish market",
          "day" => 1,
          "time" => "08:30",
          "place" => "fish market"
        }
      ]

      context =
        Map.merge(@owner, %{
          place_lookup: searching(%{"fish market" => found([@far])}),
          session_id: session
        })

      opts = [
        repo: ctx.repo,
        now: @now,
        reply_blocks: ctx.holder,
        notifier: fn _c -> :ok end,
        placer: fn -> :ok end
      ]

      assert {:ok, answer} = Registry.edit(%{"trip" => "Varonne", "ops" => ops}, context, opts)

      assert answer.text ==
               "Varonne · rev 1 · created; 1 stop added · 1 day, 1 stop · 0 placed\n" <>
                 "Not placed, this trip has no place to search near, so each is only the " <>
                 "first result anywhere: give its day a near (a town or city with its region " <>
                 "and country) and the place again, or its link if that is the place meant:\n" <>
                 ~s([2] "Fish market": "Atlanta Fish Market, Pharr Road, Atlanta" · ) <>
                 "https://maps.apple.com/place?place-id=I77\n" <> @report

      assert searched() == [%{query: "fish market", count: 5}]
      assert %{place: nil} = Enum.find(rows!(ctx, "Varonne"), &(&1.n == 2))

      assert {:ok, %{name: "Atlanta Fish Market"}} =
               ReplyBlocks.place_by_url(ctx.holder, @conversation, @far.source_url)

      assert_receive {:telemetry, [:fermix, :trip, :edit], %{placed: 0, offered: 1}, _metadata}
    end

    test "a two-city trip: a day's near wins over the trip's, so its stop is looked up and placed there",
         ctx do
      lisbon = "Lisbon, Portugal"
      porto = "Porto, Portugal"
      lift = place("Elevador do Largo", @quay, 4)
      bookshop = place("Livraria das Pedras", @tower, 5)

      ops = [
        %{"op" => "create", "days" => 3, "near" => lisbon},
        %{"op" => "day", "day" => 3, "near" => porto},
        %{"op" => "add", "text" => "Lift", "day" => 1, "place" => "Elevador do Largo"},
        %{"op" => "add", "text" => "Bookshop", "day" => 3, "place" => "Livraria das Pedras"}
      ]

      results = %{
        "Elevador do Largo" => found([lift]),
        "Livraria das Pedras" => found([bookshop])
      }

      assert {:ok, answer} = edit(ctx, "Two cities", ops, results)
      assert answer.text =~ " · 2 placed\n"

      assert searched() == [
               %{query: "Elevador do Largo", count: 5, anchor: {:location, lisbon}},
               %{query: "Livraria das Pedras", count: 5, anchor: {:location, porto}}
             ]

      assert {:ok, %{trip: trip, rows: rows}} =
               Repo.trips_call({:read_trip, "default", "main", "Two cities"}, server: ctx.repo)

      assert trip.near == lisbon
      assert [nil, nil, ^porto] = for(%{kind: :day} = day <- rows, do: day.near)

      assert %{place: %{"name" => "Livraria das Pedras"}} =
               Enum.find(rows, &(&1.text == "Bookshop"))
    end

    test "a near the place search does not find is no anchor: offered, not placed, and said",
         ctx do
      test = self()

      search = fn request ->
        send(test, {:searched, request})

        case request do
          %{anchor: {:location, "Varonne"}} ->
            {:error, "invalid_location: Apple Maps found no place by that name", %{}}

          %{query: "fish market"} ->
            found([@far])
        end
      end

      ops = [
        %{"op" => "create", "near" => "Varonne"},
        %{"op" => "add", "text" => "Fish market", "day" => 1, "place" => "fish market"}
      ]

      context = Map.put(@owner, :place_lookup, search)

      opts = [
        repo: ctx.repo,
        now: @now,
        reply_blocks: ctx.holder,
        notifier: fn _c -> :ok end,
        placer: fn -> :ok end
      ]

      assert {:ok, answer} = Registry.edit(%{"trip" => "Varonne", "ops" => ops}, context, opts)

      assert answer.text =~
               ~s(Not placed, the place search found no place "Varonne" to search near, so ) <>
                 "each is only the first result anywhere: give its day a near it can find (a " <>
                 "town or city with its region and country) and the place again, or its link " <>
                 "if that is the place meant:\n" <>
                 ~s([2] "Fish market": "Atlanta Fish Market, Pharr Road, Atlanta" · )

      assert searched() == [
               %{query: "fish market", count: 5, anchor: {:location, "Varonne"}},
               %{query: "fish market", count: 5}
             ]

      assert %{place: nil} = Enum.find(rows!(ctx, "Varonne"), &(&1.n == 2))
    end
  end

  # A call reads its trip, looks its places up for as long as 45 s, and only
  # then commits. A looked-up place lands only on a stop whose place is still
  # the one the call read: whoever wrote in between (a device, the trip
  # placer, another turn) stands, the rest of the call lands, and the answer
  # names the stop.
  describe "a stop whose place changed while the call looked it up" do
    @mercado %{
      "name" => "Mercado do Cais",
      "location" => %{"latitude" => 41.1421, "longitude" => -8.6102}
    }
    @left "Place left as it is, these stops changed or were added while this call was " <>
            "working, so what the call gave for each one's place was not applied"
    # How long the test waits for a held lookup to start and for the call's answer.
    @arrival_ms 10_000

    @two_places [
      %{"op" => "edit", "n" => 2, "time" => "09:00", "place" => "Cais Velho"},
      %{"op" => "edit", "n" => 3, "place" => "Torre de Vale Escuro"}
    ]

    # A place search that holds each lookup open: it tells the test which
    # lookup waits, and answers once the test releases it, from `results`
    # over the places both stops are found as.
    defp held(results) do
      test = self()

      results =
        Map.merge(
          %{
            "Cais Velho" => found([place("Cais Velho", @quay, 2)]),
            "Torre de Vale Escuro" => found([place("Torre de Vale Escuro", @tower, 1)])
          },
          results
        )

      fn %{query: query} ->
        send(test, {:held, query, self()})

        receive do
          :release -> Map.fetch!(results, query)
        end
      end
    end

    defp store_opts(ctx) do
      [
        repo: ctx.repo,
        now: @now,
        reply_blocks: ctx.holder,
        notifier: fn _c -> :ok end,
        placer: fn -> :ok end
      ]
    end

    # Quay [2] and Tower [3] on Day 1 of a new trip.
    defp two_stops!(ctx) do
      ops = [
        %{"op" => "create", "near" => @town},
        %{"op" => "add", "text" => "Quay", "day" => 1},
        %{"op" => "add", "text" => "Tower", "day" => 1}
      ]

      assert {:ok, _answer} = edit(ctx, "Varonne", ops, %{})
      [_day, quay, tower] = rows!(ctx, "Varonne")
      %{quay: quay, tower: tower}
    end

    # A call run beside the test, which holds its lookups: `meanwhile` runs
    # while the call's first lookup is held, then each lookup is released in
    # turn and the call's answer comes back. `opts`: the call's `session`,
    # and `results` the held search answers some words with.
    defp edited_while(ctx, ops, meanwhile, opts \\ []) do
      test = self()
      context = Map.put(@owner, :place_lookup, held(Keyword.get(opts, :results, %{})))
      session = Keyword.get(opts, :session)
      context = if session, do: Map.put(context, :session_id, session), else: context
      params = %{"trip" => "Varonne", "ops" => ops}
      call = fn -> send(test, {:edited, Registry.edit(params, context, store_opts(ctx))}) end
      start_supervised!({Task, call}, id: :held_call)

      # A place given empty is a clear, which looks nothing up.
      looked_up = for %{"place" => words} <- ops, words != "", do: words

      for {words, index} <- Enum.with_index(looked_up) do
        assert_receive {:held, ^words, lookup}, @arrival_ms
        if index == 0, do: meanwhile.()
        send(lookup, :release)
      end

      assert_receive {:edited, result}, @arrival_ms
      result
    end

    # The call's edit events, captured under a session of its own.
    defp counted do
      session = "main-#{System.unique_integer([:positive])}"
      TelemetryCapture.attach([[:fermix, :trip, :edit]], session_id: session)
      session
    end

    # Each stop that waits for its place, by row id, with its words.
    defp waits(ctx) do
      assert {:ok, %{waits: waits}} = Registry.take_waits(@now, 20, store_opts(ctx))
      Map.new(waits, &{&1.row_id, &1.words})
    end

    # The trip placer's take: the one stop that waits.
    defp taken!(ctx) do
      assert {:ok, %{waits: [wait]}} = Registry.take_waits(@now, 20, store_opts(ctx))
      wait
    end

    # The trip placer's write for a `wait` it took, its words found as `name`.
    defp placer_writes!(ctx, wait, name) do
      found = %{outcomes: [{wait.row_id, {:placed, place(name, @quay, 7)}}], sent: [wait.row_id]}
      owner = Map.take(wait, [:trip_id, :owner_id, :agent_id])
      looked = %{outcomes: [], sent: [], lookups: 1, stop_reason: nil, stop_code: nil}

      Registry.place_waiting(
        owner,
        Waiting.settle([wait], found, @now),
        %{found: looked, backend: "computer"},
        store_opts(ctx)
      )
    end

    defp phone!(ctx, row, fields) do
      params = %{
        "client_msg_id" => "phone-#{System.unique_integer([:positive])}",
        "trip_id" => row.trip_id,
        "op" => Map.merge(%{"op" => "edit", "row_id" => row.id}, fields)
      }

      opts = Keyword.put(store_opts(ctx), :made_via, "phone")
      assert {:ok, %{duplicate: false}} = Registry.device_edit(params, :independent, opts)
    end

    defp stop(ctx, n), do: Enum.find(rows!(ctx, "Varonne"), &(&1.n == n))

    test "a device's place stands, and the call's other fields and its other place land", ctx do
      %{quay: quay} = two_stops!(ctx)
      pick = fn -> phone!(ctx, quay, %{"place" => @mercado}) end

      assert {:ok, _answer} = edited_while(ctx, @two_places, pick)

      assert stop(ctx, 2).place == @mercado
      assert stop(ctx, 2).time == "09:00"
      assert %{"name" => "Torre de Vale Escuro"} = stop(ctx, 3).place
    end

    test "the answer names the stop whose place was left, and counts it as not placed", ctx do
      %{quay: quay} = two_stops!(ctx)
      pick = fn -> phone!(ctx, quay, %{"place" => @mercado}) end

      assert {:ok, answer} = edited_while(ctx, @two_places, pick)

      assert answer.text ==
               ~s(Varonne · rev 3 · edited [2] "Quay"; edited [3] "Tower" · 1 day, 2 stops) <>
                 " · 1 placed\n" <>
                 ~s([3] "Tower": "Torre de Vale Escuro, 1 Rua Inventada, Varonne"\n) <>
                 @left <> ~s(: [2] "Quay".\n) <> @report
    end

    test "the call's event counts the place left", ctx do
      session = "main-#{System.unique_integer([:positive])}"
      TelemetryCapture.attach([[:fermix, :trip, :edit]], session_id: session)
      %{quay: quay} = two_stops!(ctx)
      pick = fn -> phone!(ctx, quay, %{"place" => @mercado}) end

      assert {:ok, _answer} = edited_while(ctx, @two_places, pick, session: session)

      assert_receive {:telemetry, [:fermix, :trip, :edit], measurements, %{outcome: :ok}}
      assert %{lookups: 2, placed: 2, places_left: 1} = measurements
    end

    test "a place another turn took away meanwhile stays away", ctx do
      %{quay: quay} = two_stops!(ctx)
      phone!(ctx, quay, %{"place" => @mercado})

      clear = fn ->
        assert {:ok, _answer} =
                 edit(ctx, "Varonne", [%{"op" => "edit", "n" => 2, "place" => ""}], %{})
      end

      assert {:ok, answer} = edited_while(ctx, @two_places, clear)

      assert %{place: nil, time: "09:00"} = stop(ctx, 2)
      assert answer.text =~ @left <> ~s(: [2] "Quay".)
    end

    # The stop's first words wait for a Mac; the placer places them while a
    # later call looks other words up for the same stop.
    test "a place the trip placer gave meanwhile stands", ctx do
      %{quay: quay} = two_stops!(ctx)
      away = {:error, "computer_away: no Mac that looks places up is online", %{attempt: 0}}
      first = [%{"op" => "edit", "n" => 2, "place" => "Mercado do Cais"}]
      assert {:ok, _answer} = edit(ctx, "Varonne", first, %{"Mercado do Cais" => away})

      placer = fn ->
        assert {:ok, %{waits: [wait]}} = Registry.take_waits(@now, 20, store_opts(ctx))
        market = place("Mercado do Cais", @quay, 7)
        found = %{outcomes: [{quay.id, {:placed, market}}], sent: [quay.id]}
        owner = %{trip_id: quay.trip_id, owner_id: "default", agent_id: "main"}
        looked = %{outcomes: [], sent: [], lookups: 1, stop_reason: nil, stop_code: nil}

        assert {:ok, %{placed: [_stop]}} =
                 Registry.place_waiting(
                   owner,
                   Waiting.settle([wait], found, @now),
                   %{found: looked, backend: "computer"},
                   store_opts(ctx)
                 )
      end

      assert {:ok, answer} = edited_while(ctx, @two_places, placer)

      assert %{place: %{"name" => "Mercado do Cais"}, time: "09:00"} = stop(ctx, 2)
      assert answer.text =~ @left <> ~s(: [2] "Quay".)
    end

    test "a change meanwhile that keeps the stop's place does not hold the looked-up place back",
         ctx do
      %{quay: quay} = two_stops!(ctx)
      retime = fn -> phone!(ctx, quay, %{"note" => "Bring cash"}) end

      assert {:ok, answer} = edited_while(ctx, @two_places, retime)

      assert answer.text =~ " · 2 placed\n"
      assert %{place: %{"name" => "Cais Velho"}, note: "Bring cash"} = stop(ctx, 2)
    end

    test "with no change meanwhile the call lands and answers as it always did", ctx do
      session = "main-#{System.unique_integer([:positive])}"
      TelemetryCapture.attach([[:fermix, :trip, :edit]], session_id: session)
      two_stops!(ctx)

      assert {:ok, answer} = edited_while(ctx, @two_places, fn -> :ok end, session: session)

      assert answer.text ==
               ~s(Varonne · rev 2 · edited [2] "Quay"; edited [3] "Tower" · 1 day, 2 stops) <>
                 " · 2 placed\n" <>
                 ~s([2] "Quay": "Cais Velho, 2 Rua Inventada, Varonne"\n) <>
                 ~s([3] "Tower": "Torre de Vale Escuro, 1 Rua Inventada, Varonne")

      assert %{place: %{"name" => "Cais Velho"}, time: "09:00"} = stop(ctx, 2)
      assert %{place: %{"name" => "Torre de Vale Escuro"}} = stop(ctx, 3)
      assert_receive {:telemetry, [:fermix, :trip, :edit], %{lookups: 2, placed: 2}, _metadata}
    end

    test "a stop the call itself adds takes its looked-up place, whatever changed meanwhile",
         ctx do
      %{quay: quay} = two_stops!(ctx)
      pick = fn -> phone!(ctx, quay, %{"place" => @mercado}) end
      ops = [%{"op" => "add", "text" => "Old quay", "after" => 2, "place" => "Cais Velho"}]

      assert {:ok, answer} = edited_while(ctx, ops, pick)

      assert answer.text =~ " · 1 placed\n"
      assert %{place: %{"name" => "Cais Velho"}} = stop(ctx, 4)
      assert stop(ctx, 2).place == @mercado
    end

    test "a stop removed meanwhile refuses the call as an op on a row that is gone does", ctx do
      %{quay: quay} = two_stops!(ctx)

      remove = fn ->
        params = %{
          "client_msg_id" => "phone-remove",
          "trip_id" => quay.trip_id,
          "op" => %{"op" => "remove", "row_id" => quay.id}
        }

        assert {:ok, _removed} = Registry.device_edit(params, :independent, store_opts(ctx))
      end

      assert {:error, {:op_failed, 1, {:no_row, 2}} = reason} =
               edited_while(ctx, @two_places, remove)

      assert Registry.describe_error(reason) ==
               "This trip has no row [2]; read it again for its numbers. Nothing in this " <>
                 "call was changed (op 1)."

      assert %{place: nil} = stop(ctx, 3)
    end
  end

  # The same rule for every way a call writes a stop's place: a place looked
  # up, words saved to wait for the trip placer, and a clear. What a stop
  # holds for its place is its place and the words it waits for, together, so
  # a wait another writer saved meanwhile is a change too. A device's edit
  # and the placer's write are not held back.
  describe "a wait or a clear, while the call looked places up" do
    @away {:error, "computer_away: no Mac that looks places up is online", %{attempt: 0}}
    @pier %{
      "name" => "Cais do Pescador",
      "location" => %{"latitude" => 41.1433, "longitude" => -8.6121}
    }
    @prado [%{"op" => "edit", "n" => 2, "place" => "Prado"}]

    # Another turn that gives Quay words whose lookup waits: Quay keeps its
    # place and waits for "Prado".
    defp prado_waits(ctx) do
      fn -> assert {:ok, _answer} = edit(ctx, "Varonne", @prado, %{"Prado" => @away}) end
    end

    test "words that would wait save no wait on a stop a device placed meanwhile", ctx do
      session = counted()
      %{quay: quay} = two_stops!(ctx)
      pick = fn -> phone!(ctx, quay, %{"place" => @mercado}) end
      ops = [%{"op" => "edit", "n" => 2, "time" => "09:00", "place" => "Cais Velho"}]
      held = [session: session, results: %{"Cais Velho" => @away}]

      assert {:ok, answer} = edited_while(ctx, ops, pick, held)

      assert waits(ctx) == %{}
      assert stop(ctx, 2).place == @mercado and stop(ctx, 2).time == "09:00"

      assert answer.text ==
               ~s(Varonne · rev 3 · edited [2] "Quay" · 1 day, 2 stops · 0 placed\n) <>
                 @left <> ~s(: [2] "Quay".\n) <> @report

      assert_receive {:telemetry, [:fermix, :trip, :edit], measurements, %{outcome: :ok}}
      assert %{not_looked_up: 1, places_left: 1} = measurements
    end

    test "a clear is left on a stop a device placed meanwhile; the call's other place lands",
         ctx do
      session = counted()
      %{quay: quay} = two_stops!(ctx)
      phone!(ctx, quay, %{"place" => @pier})
      pick = fn -> phone!(ctx, quay, %{"place" => @mercado}) end

      ops = [
        %{"op" => "edit", "n" => 2, "place" => ""},
        %{"op" => "edit", "n" => 3, "place" => "Torre de Vale Escuro"}
      ]

      assert {:ok, answer} = edited_while(ctx, ops, pick, session: session)

      assert stop(ctx, 2).place == @mercado
      assert %{"name" => "Torre de Vale Escuro"} = stop(ctx, 3).place

      assert answer.text ==
               ~s(Varonne · rev 4 · edited [3] "Tower" · 1 day, 2 stops · 1 placed\n) <>
                 ~s([3] "Tower": "Torre de Vale Escuro, 1 Rua Inventada, Varonne"\n) <>
                 @left <> ~s(: [2] "Quay".\n) <> @report

      assert_receive {:telemetry, [:fermix, :trip, :edit], measurements, %{outcome: :ok}}
      assert %{lookups: 1, placed: 1, places_left: 1} = measurements
    end

    test "a wait another turn saved meanwhile is neither replaced nor ended; the placer places it",
         ctx do
      session = counted()
      %{quay: quay} = two_stops!(ctx)

      assert {:ok, answer} = edited_while(ctx, @two_places, prado_waits(ctx), session: session)

      assert %{place: nil, time: "09:00"} = stop(ctx, 2)
      assert waits(ctx) == %{quay.id => "Prado"}
      assert answer.text =~ " · 1 placed\n"
      assert answer.text =~ "\n" <> @left <> ~s(: [2] "Quay".\n)

      assert_receive {:telemetry, [:fermix, :trip, :edit], measurements, %{outcome: :ok}}
      assert %{placed: 2, places_left: 1} = measurements

      assert {:ok, %{placed: [_stop], superseded: 0}} =
               placer_writes!(ctx, taken!(ctx), "Mercado do Prado")

      assert %{place: %{"name" => "Mercado do Prado"}} = stop(ctx, 2)
    end

    test "words that would wait do not replace a wait another turn saved meanwhile", ctx do
      %{quay: quay} = two_stops!(ctx)
      ops = [%{"op" => "edit", "n" => 2, "place" => "Cais Velho"}]

      assert {:ok, answer} =
               edited_while(ctx, ops, prado_waits(ctx), results: %{"Cais Velho" => @away})

      assert waits(ctx) == %{quay.id => "Prado"}
      refute answer.text =~ "saved and will be placed"
      assert answer.text =~ "\n" <> @left <> ~s(: [2] "Quay".\n)
    end

    # The event counts stops, as the answer names them: a stop two of the
    # call's ops gave a place is one stop left.
    test "a stop left is counted once, however many of the call's ops gave its place", ctx do
      session = counted()
      %{quay: quay} = two_stops!(ctx)
      phone!(ctx, quay, %{"place" => @pier})
      pick = fn -> phone!(ctx, quay, %{"place" => @mercado}) end

      ops = [
        %{"op" => "edit", "n" => 2, "place" => ""},
        %{"op" => "edit", "n" => 2, "place" => "Cais Velho"}
      ]

      assert {:ok, answer} = edited_while(ctx, ops, pick, session: session)

      assert stop(ctx, 2).place == @mercado

      assert answer.text ==
               ~s(Varonne · rev 3 · nothing changed · 1 day, 2 stops · 0 placed\n) <>
                 @left <> ~s(: [2] "Quay".\n) <> @report

      assert_receive {:telemetry, [:fermix, :trip, :edit], measurements, %{outcome: :ok}}
      assert %{placed: 1, places_left: 1} = measurements
    end

    # A stop the call itself removes after an op left its place was not left
    # as it was: the answer names none, and the event counts none.
    test "a stop the call removes after leaving its place is not counted as left", ctx do
      session = counted()
      %{quay: quay} = two_stops!(ctx)
      phone!(ctx, quay, %{"place" => @pier})
      pick = fn -> phone!(ctx, quay, %{"place" => @mercado}) end

      ops = [
        %{"op" => "edit", "n" => 2, "place" => ""},
        %{"op" => "remove", "n" => 2},
        %{"op" => "edit", "n" => 3, "place" => "Torre de Vale Escuro"}
      ]

      assert {:ok, answer} = edited_while(ctx, ops, pick, session: session)

      assert answer.text ==
               ~s(Varonne · rev 4 · removed [2] "Quay"; edited [3] "Tower" · 1 day, 1 stop) <>
                 " · 1 placed\n" <>
                 ~s([3] "Tower": "Torre de Vale Escuro, 1 Rua Inventada, Varonne")

      assert_receive {:telemetry, [:fermix, :trip, :edit], measurements, %{outcome: :ok}}
      assert %{placed: 1, places_left: 0} = measurements
    end

    # A device's edit carries no read of the trip, so nothing holds it back.
    test "a device's clear and a device's place land whatever was written before them", ctx do
      %{quay: quay, tower: tower} = two_stops!(ctx)
      phone!(ctx, quay, %{"place" => @pier})
      ops = [hd(@prado), %{"op" => "edit", "n" => 3, "place" => "Ribeira"}]
      assert {:ok, _answer} = edit(ctx, "Varonne", ops, %{"Prado" => @away, "Ribeira" => @away})
      assert map_size(waits(ctx)) == 2

      phone!(ctx, quay, %{"unplace" => true})
      phone!(ctx, tower, %{"place" => @mercado})

      assert %{place: nil} = stop(ctx, 2)
      assert stop(ctx, 3).place == @mercado
      assert waits(ctx) == %{}
    end

    # The same while a model's call is in flight: whatever that call read, the
    # device's clear, place and words land whole and end the stops' waits.
    test "a device's clear and place land in full while a model's call holds its lookups", ctx do
      %{quay: quay, tower: tower} = two_stops!(ctx)
      phone!(ctx, quay, %{"place" => @pier})
      ops = [hd(@prado), %{"op" => "edit", "n" => 3, "place" => "Ribeira"}]
      assert {:ok, _answer} = edit(ctx, "Varonne", ops, %{"Prado" => @away, "Ribeira" => @away})
      assert map_size(waits(ctx)) == 2

      device = fn ->
        phone!(ctx, quay, %{"unplace" => true})
        phone!(ctx, tower, %{"place" => @mercado, "text" => "Tower gate"})
        assert %{place: nil} = stop(ctx, 2)
        assert %{place: @mercado, text: "Tower gate"} = stop(ctx, 3)
        assert waits(ctx) == %{}
      end

      assert {:ok, answer} = edited_while(ctx, @two_places, device)

      assert %{place: nil, time: "09:00"} = stop(ctx, 2)
      assert stop(ctx, 3).place == @mercado
      assert answer.text =~ @left <> ~s(: [2] "Quay", [3] "Tower gate".\n)
    end

    # After the commit: words the call saved to wait, on a stop unchanged then,
    # and a device's place landing after the placer took the wait and before
    # it writes. The device's edit ends the wait, so the placer writes nothing.
    test "a device's place after the call ends its wait, so the placer writes nothing over it",
         ctx do
      %{quay: quay} = two_stops!(ctx)
      ops = [%{"op" => "edit", "n" => 2, "place" => "Cais Velho"}]
      assert {:ok, _answer} = edit(ctx, "Varonne", ops, %{"Cais Velho" => @away})
      wait = taken!(ctx)

      phone!(ctx, quay, %{"place" => @mercado})

      assert {:ok, %{placed: [], superseded: 1}} = placer_writes!(ctx, wait, "Cais Velho")
      assert stop(ctx, 2).place == @mercado
      assert waits(ctx) == %{}
    end

    # Nothing to look up: the call reads its trip a moment before it commits.
    test "a clear in a call that looks nothing up lands and answers as it always did", ctx do
      %{quay: quay} = two_stops!(ctx)
      phone!(ctx, quay, %{"place" => @pier})
      prado_waits(ctx).()

      assert {:ok, answer} =
               edit(ctx, "Varonne", [%{"op" => "edit", "n" => 2, "place" => ""}], %{})

      assert answer.text == ~s(Varonne · rev 3 · edited [2] "Quay" · 1 day, 2 stops)
      assert %{place: nil} = stop(ctx, 2)
      assert waits(ctx) == %{}
    end

    # The moment between that read and the commit is the same window as a
    # lookup's seconds, to the same rule: a device's place landing in it stands.
    test "a clear in a call that looks nothing up is left on a stop a device placed since its read",
         ctx do
      session = counted()
      test = self()
      %{quay: quay} = two_stops!(ctx)
      phone!(ctx, quay, %{"place" => @pier})

      pick = fn ->
        params = %{
          "client_msg_id" => "phone-between",
          "trip_id" => quay.trip_id,
          "op" => %{"op" => "edit", "row_id" => quay.id, "place" => @mercado}
        }

        send(test, {:picked, Registry.device_edit(params, :independent, store_opts(ctx))})
      end

      store = start_supervised!({StoreWithAWriteBetween, {ctx.repo, pick}})
      context = @owner |> Map.put(:place_lookup, searching(%{})) |> Map.put(:session_id, session)
      params = %{"trip" => "Varonne", "ops" => [%{"op" => "edit", "n" => 2, "place" => ""}]}

      opts = Keyword.put(store_opts(ctx), :repo, store)

      assert {:ok, answer} = Registry.edit(params, context, opts)
      assert_received {:picked, {:ok, %{duplicate: false}}}

      assert stop(ctx, 2).place == @mercado

      assert answer.text ==
               ~s(Varonne · rev 3 · nothing changed · 1 day, 2 stops · 0 placed\n) <>
                 @left <> ~s(: [2] "Quay".\n) <> @report

      assert_receive {:telemetry, [:fermix, :trip, :edit], measurements, %{outcome: :ok}}
      assert %{lookups: 0, places_left: 1} = measurements
    end

    # Its read refuses what the store's transaction refused, in the same
    # words, and its event is a refusal's.
    test "a call that only clears is refused as it always was", ctx do
      session = counted()
      context = @owner |> Map.put(:place_lookup, searching(%{})) |> Map.put(:session_id, session)
      two_stops!(ctx)
      clear = %{"op" => "edit", "n" => 2, "place" => ""}

      refusals = [
        {"Nowhere", [clear], {:no_trip, "Nowhere", [{"Varonne", false}]},
         ~s(No trip is named "Nowhere"; the trips are "Varonne". To make one, start the call ) <>
           "with a create op, and only when the owner names a new trip."},
        {"Varonne", [%{clear | "n" => 9}], {:op_failed, 1, {:no_row, 9}},
         "This trip has no row [9]; read it again for its numbers. Nothing in this call was " <>
           "changed (op 1)."},
        {"Varonne", [%{clear | "n" => 1}], {:op_failed, 1, {:not_a_stop, 1}},
         "[1] is a day, not a stop; a day op names a day. Nothing in this call was changed (op 1)."},
        {"Varonne", [%{"op" => "create"}, clear], {:op_failed, 1, {:title_taken, "Varonne"}},
         ~s(A trip named "Varonne" already exists; name another, or change that one. ) <>
           "Nothing in this call was changed (op 1)."},
        {"Ostrel", [%{"op" => "create"}, clear], {:op_failed, 2, {:no_row, 2}},
         "This trip has no row [2]; read it again for its numbers. Nothing in this call was " <>
           "changed (op 2)."}
      ]

      for {trip, ops, reason, sentence} <- refusals do
        params = %{"trip" => trip, "ops" => ops}
        assert Registry.edit(params, context, store_opts(ctx)) == {:error, reason}
        assert Registry.describe_error(reason) == sentence

        assert_receive {:telemetry, [:fermix, :trip, :edit], measurements, %{outcome: :refused}}
        assert %{trips: 0, lookups: 0, places_left: 0} = measurements
      end

      assert [%{title: "Varonne", rev: 1}] = trips(ctx)
    end

    test "a create with a clear makes its trip and answers as a create does", ctx do
      ops = [
        %{"op" => "create", "near" => @town},
        %{"op" => "add", "text" => "Quay", "day" => 1},
        %{"op" => "edit", "n" => 2, "place" => ""}
      ]

      assert {:ok, answer} = edit(ctx, "Varonne", ops, %{})

      assert answer.text ==
               ~s(Varonne · rev 1 · created; 1 stop added; edited [2] "Quay" · 1 day, 1 stop)

      assert %{place: nil} = stop(ctx, 2)
    end

    defp trips(ctx) do
      assert {:ok, trips} = Repo.trips_call({:index, "default", "main"}, server: ctx.repo)
      trips
    end
  end
end
