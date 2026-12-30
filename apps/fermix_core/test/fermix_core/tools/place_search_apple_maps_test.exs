defmodule FermixCore.Tools.PlaceSearch.AppleMapsTest do
  @moduledoc """
  The Apple Maps adapter against helper-output fixtures (M72 §14.3): a shell
  script stands in for `fermix-maps`, records the request line it was handed,
  prints a canned object and exits with a chosen status. On a Mac it is spawned
  through the real disclaim shim, as the helper is.
  """

  use ExUnit.Case, async: true

  alias FermixCore.Tools.PlaceSearch.AppleMaps
  alias FermixTestSupport.SafeRm

  # A process-group kill lands at once, but the kernel reaps on its own
  # schedule: a bound for process work, never a sleep.
  @process_bound_ms 10_000

  # Raw fields as the helper prints them for a Suwanee search (the live run of
  # 2026-10-16), plus the shapes the adapter has to drop or rewrite.
  @taqueria %{
    "name" => "Tequila Mama Taqueria",
    "latitude" => 34.0555026,
    "longitude" => -84.0647238,
    "identifier" => "I15D3EC7F56AE8D5C",
    "url" => "https://tequilamama.com",
    "phone" => "+1 (678) 456-3131",
    "category" => "MKPOICategoryRestaurant",
    "address" => "340 Town Center Ave, Suwanee, GA  30024, United States"
  }
  @http_site %{
    "name" => "Beto's Tacos",
    "latitude" => 34.043542,
    "longitude" => -84.0541653,
    "identifier" => "I47957D91CD7E2F7B",
    "url" => "http://betostacos.com",
    "category" => "MKPOICategoryRestaurant"
  }

  setup do
    dir = SafeRm.make_tmp_dir!("apple-maps-adapter")
    on_exit(fn -> SafeRm.rm_rf!(dir) end)
    %{dir: dir}
  end

  describe "spawn_plan/3" do
    test "macOS spawns the helper through the disclaim shim" do
      assert AppleMaps.spawn_plan("/priv/fermix-maps", {:unix, :darwin}, "/priv/disclaim") ==
               {:ok, {"/priv/disclaim", ["/priv/fermix-maps"]}}
    end

    test "macOS without the shim refuses, and never spawns undisclaimed" do
      assert {:error, reason} = AppleMaps.spawn_plan("/priv/fermix-maps", {:unix, :darwin}, nil)
      assert reason =~ "provider_error: macOS disclaim shim is not built"
    end

    test "another host spawns the helper directly" do
      assert AppleMaps.spawn_plan("/priv/fermix-maps", {:unix, :linux}, nil) ==
               {:ok, {"/priv/fermix-maps", []}}
    end
  end

  describe "the record (places/2, pure)" do
    test "a place becomes the M31 record with Apple's page and identifier" do
      assert {:ok, [place]} = AppleMaps.places([@taqueria], named())

      assert place == %{
               name: "Tequila Mama Taqueria",
               canonical_url: "https://tequilamama.com",
               source_url: "https://maps.apple.com/place?place-id=I15D3EC7F56AE8D5C",
               apple_place_id: "I15D3EC7F56AE8D5C",
               location: %{latitude: 34.0555026, longitude: -84.0647238},
               address: "340 Town Center Ave, Suwanee, GA 30024, United States",
               contact: %{telephone: "+1 (678) 456-3131"},
               categories: ["restaurant"]
             }
    end

    test "an HTTP site is dropped, never rewritten, and the place keeps Apple's page" do
      assert {:ok, [place]} = AppleMaps.places([@http_site], named())

      refute Map.has_key?(place, :canonical_url)
      assert place.source_url == "https://maps.apple.com/place?place-id=I47957D91CD7E2F7B"
    end

    test "a place with neither an identifier nor an HTTPS site, or with no name, is dropped" do
      no_page = @http_site |> Map.delete("identifier")
      no_name = @taqueria |> Map.delete("name")
      site_only = @taqueria |> Map.delete("identifier")

      assert {:ok, [kept]} = AppleMaps.places([no_page, no_name, site_only], named())
      assert kept.canonical_url == "https://tequilamama.com"
      refute Map.has_key?(kept, :source_url)
      refute Map.has_key?(kept, :apple_place_id)
    end

    test "rating, price, hours, description, cuisines and pictures are absent" do
      assert {:ok, [place]} = AppleMaps.places([@taqueria], named())

      for key <- [:rating, :price_range, :opening_hours, :description, :cuisines, :media] do
        refute Map.has_key?(place, key), "#{key} is not MapKit's to give"
      end
    end

    test "a category is one snake-case word" do
      for {raw, word} <- [
            {"MKPOICategoryRestaurant", "restaurant"},
            {"MKPOICategoryNationalPark", "national_park"},
            {"MKPOICategoryEVCharger", "ev_charger"},
            {"MKPOICategoryATM", "atm"}
          ] do
        assert {:ok, [place]} = AppleMaps.places([Map.put(@taqueria, "category", raw)], named())
        assert place.categories == [word]
      end
    end

    test "a category that is not an MKPOICategory name is a changed parser, not a guess" do
      assert {:error, "parser_changed: category" <> _rest} =
               AppleMaps.places([Map.put(@taqueria, "category", "restaurant")], named())
    end

    test "a multi-line address reads as one line" do
      address = "〒100-0005\n東京都千代田区\n丸の内1丁目9-1"

      assert {:ok, [place]} = AppleMaps.places([Map.put(@taqueria, "address", address)], named())
      assert place.address == "〒100-0005, 東京都千代田区, 丸の内1丁目9-1"
    end

    test "distance is great-circle from explicit coordinates, in the caller's units" do
      coordinates = %{query: "tacos", anchor: {:coordinates, 34.0515, -84.0713}}

      assert {:ok, [metric]} = AppleMaps.places([@taqueria], coordinates)
      assert metric.distance == %{value: 0.75, units: "km"}

      assert {:ok, [imperial]} =
               AppleMaps.places([@taqueria], Map.put(coordinates, :units, :imperial))

      assert imperial.distance == %{value: 0.47, units: "mi"}
    end

    test "a named area or an unanchored query has no distance" do
      for request <- [named(), %{query: "tacos"}] do
        assert {:ok, [place]} = AppleMaps.places([@taqueria], request)
        refute Map.has_key?(place, :distance)
      end
    end

    test "at most ten places, in MapKit's order" do
      raw = Enum.map(1..14, &Map.put(@taqueria, "name", "Place #{&1}"))

      assert {:ok, places} = AppleMaps.places(raw, named())
      assert Enum.map(places, & &1.name) == Enum.map(1..10, &"Place #{&1}")
    end

    test "a field of an unexpected type is a changed parser" do
      for {key, value} <- [
            {"name", 7},
            {"identifier", 7},
            {"url", true},
            {"latitude", "34"},
            {"phone", 1},
            {"address", []},
            {"category", 1}
          ] do
        assert {:error, "parser_changed: " <> _detail} =
                 AppleMaps.places([Map.put(@taqueria, key, value)], named()),
               "#{key} of the wrong type was accepted"
      end

      assert {:error, "parser_changed: " <> _} =
               AppleMaps.places([Map.delete(@taqueria, "longitude")], named())

      assert {:error, "parser_changed: " <> _} = AppleMaps.places(["a place"], named())
    end
  end

  describe "the one-shot spawn" do
    test "a named area travels as one request line on stdin, never on the command line", ctx do
      helper = fake_helper(ctx.dir, %{"places" => [@taqueria]}, 0)

      assert {:ok, [place], %{}} = AppleMaps.search(named(), helper_opts(helper))
      assert place.apple_place_id == "I15D3EC7F56AE8D5C"

      assert recorded_request(ctx.dir) == %{
               "query" => "tacos",
               "anchor" => %{"kind" => "location", "location" => "Suwanee, GA"}
             }

      assert recorded_args(ctx.dir) == []
    end

    test "coordinates carry their radius, the default when none was given", ctx do
      helper = fake_helper(ctx.dir, %{"places" => []}, 0)
      request = %{query: "tacos", anchor: {:coordinates, 34.05, -84.07}}

      assert {:ok, [], %{}} = AppleMaps.search(request, helper_opts(helper))

      assert recorded_request(ctx.dir)["anchor"] == %{
               "kind" => "coordinates",
               "latitude" => 34.05,
               "longitude" => -84.07,
               "radius_meters" => 5_000
             }

      assert {:ok, [], %{}} =
               AppleMaps.search(Map.put(request, :radius_meters, 1_500), helper_opts(helper))

      assert recorded_request(ctx.dir)["anchor"]["radius_meters"] == 1_500
    end

    test "a query with no anchor goes to MapKit as written", ctx do
      helper = fake_helper(ctx.dir, %{"places" => []}, 0)

      assert {:ok, [], %{}} =
               AppleMaps.search(%{query: "Eiffel Tower Paris"}, helper_opts(helper))

      assert recorded_request(ctx.dir)["anchor"] == %{"kind" => "query_only"}
    end

    test "each failure exit is its own tag, with the framework's words", ctx do
      for {status, tag} <- [
            {64, "provider_error"},
            {65, "invalid_location"},
            {66, "rate_limited"},
            {67, "network"},
            {68, "provider_error"},
            {69, "network"}
          ] do
        words = %{"error" => %{"message" => "MKErrorDomain #{status}: <b>The</b> operation"}}
        helper = fake_helper(ctx.dir, words, status)

        assert {:error, reason, %{}} = AppleMaps.search(named(), helper_opts(helper))
        assert String.starts_with?(reason, tag <> ": "), "exit #{status} read as #{reason}"
        assert reason =~ "(MKErrorDomain #{status}: The operation)"
      end
    end

    test "a throttled search is rate_limited and names the throttle", ctx do
      helper = fake_helper(ctx.dir, %{"error" => %{"message" => "GEOErrorDomain -3"}}, 66)

      assert {:error, "rate_limited: Apple Maps is throttling searches from this Mac" <> _, %{}} =
               AppleMaps.search(named(), helper_opts(helper))
    end

    test "a disclaim shim exit and an unknown exit are provider errors that say whose", ctx do
      for status <- [70, 71, 72, 74, 75] do
        helper = fake_helper(ctx.dir, "", status)

        assert {:error, reason, %{}} = AppleMaps.search(named(), helper_opts(helper))
        assert reason =~ "provider_error: the disclaim shim could not start"
        assert reason =~ "(exit #{status})"
      end

      helper = fake_helper(ctx.dir, "", 1)

      assert {:error, "provider_error: the Apple Maps helper exited with status 1", %{}} =
               AppleMaps.search(named(), helper_opts(helper))
    end

    test "stdout that is not the places object is a changed parser", ctx do
      for stdout <- ["not json", %{"results" => []}, %{"places" => "none"}] do
        helper = fake_helper(ctx.dir, stdout, 0)

        assert {:error, "parser_changed: " <> _detail, %{}} =
                 AppleMaps.search(named(), helper_opts(helper))
      end
    end

    test "a helper that prints past the ceiling is response_too_large", ctx do
      helper = fake_helper(ctx.dir, String.duplicate("x", 1_100_000), 0)

      assert {:error, "response_too_large: " <> _detail, %{}} =
               AppleMaps.search(named(), helper_opts(helper))
    end

    test "a helper that exits before reading its request is an answer, not a crash", ctx do
      path = Path.join(ctx.dir, "fermix-maps")
      File.write!(path, "#!/bin/sh\nexit 68\n")
      File.chmod!(path, 0o755)

      assert {:error, "provider_error: " <> _detail, %{}} =
               AppleMaps.search(named(), helper_opts(path))
    end

    test "a helper that never answers is killed with its process group at the bound", ctx do
      pid_file = Path.join(ctx.dir, "helper.pid")
      path = Path.join(ctx.dir, "fermix-maps")

      File.write!(
        path,
        "#!/bin/sh\necho $$ > '#{pid_file}.part'\nmv '#{pid_file}.part' '#{pid_file}'\n" <>
          "exec sleep 3600\n"
      )

      File.chmod!(path, 0o755)

      assert {:error, "network: the Apple Maps helper did not answer within 300 ms", %{}} =
               AppleMaps.search(named(), helper_opts(path, timeout_ms: 300))

      # On a busy machine the bound can end the helper before it runs its first
      # line: it then wrote no pid, and nothing of it is left to outlive the
      # call. Otherwise the pid it wrote must be gone.
      case File.read(pid_file) do
        {:error, :enoent} ->
          :ok

        {:ok, os_pid} ->
          deadline = System.monotonic_time(:millisecond) + @process_bound_ms
          assert gone_by?(String.trim(os_pid), deadline), "the helper outlived its call"
      end
    end

    # R2#5: a trip lookup's 45 s deadline ends its task with a kill, which runs
    # no `after`; the helper and its port go with the call all the same.
    test "a call whose process is killed leaves no helper and no port behind", ctx do
      pid_file = Path.join(ctx.dir, "helper.pid")
      path = Path.join(ctx.dir, "fermix-maps")

      File.write!(
        path,
        "#!/bin/sh\necho $$ > '#{pid_file}.part'\nmv '#{pid_file}.part' '#{pid_file}'\n" <>
          "exec sleep 3600\n"
      )

      File.chmod!(path, 0o755)
      caller = spawn(fn -> AppleMaps.search(named(), helper_opts(path)) end)
      on_exit(fn -> Process.exit(caller, :kill) end)

      deadline = System.monotonic_time(:millisecond) + @process_bound_ms
      assert written_by?(pid_file, deadline), "the helper never started"
      os_pid = pid_file |> File.read!() |> String.trim()
      on_exit(fn -> kill_leftover(os_pid) end)

      port =
        Enum.find(Port.list(), &(Port.info(&1, :os_pid) == {:os_pid, String.to_integer(os_pid)}))

      assert is_port(port)

      watch = Process.monitor(caller)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^watch, :process, ^caller, :killed}

      assert gone_by?(os_pid, deadline), "the helper outlived its killed call"
      assert closed_by?(port, deadline), "the helper's port outlived its killed call"
    end

    test "a missing helper is not ready and refuses every search", ctx do
      missing = Path.join(ctx.dir, "absent/fermix-maps")

      assert {:error, reason} = AppleMaps.ready(helper_path: missing)
      assert reason =~ "provider_error: the Apple Maps helper (fermix-maps) is missing"
      assert reason =~ "reinstall"
      assert {:error, ^reason, %{}} = AppleMaps.search(named(), helper_path: missing)
    end

    test "a helper on disk is ready", ctx do
      assert :ok = AppleMaps.ready(helper_path: fake_helper(ctx.dir, %{"places" => []}, 0))
    end

    # Readiness is the spawn a search would make: on a Mac a helper without the
    # disclaim shim is not ready, rather than advertised and then refused by
    # every call.
    test "on a Mac a helper without the disclaim shim is not ready", ctx do
      helper = fake_helper(ctx.dir, %{"places" => []}, 0)
      opts = [helper_path: helper, os_type: {:unix, :darwin}, shim_path: nil]

      assert {:error, reason} = AppleMaps.ready(opts)
      assert reason =~ "provider_error: macOS disclaim shim is not built"
      assert {:error, ^reason, %{}} = AppleMaps.search(named(), opts)

      assert :ok = AppleMaps.ready(helper_path: helper, os_type: {:unix, :linux}, shim_path: nil)
    end
  end

  # A trip day's town (M89): the helper reports the geocoder's own fields and
  # the engine makes the town of them. Every name and number is invented.
  @placemark %{
    "name" => "Vessmark",
    "locality" => "Vessmark",
    "administrative_area" => "Ostrel",
    "country" => "Varonia",
    "latitude" => 41.2031,
    "longitude" => -8.4417,
    "radius_meters" => 6_412.7
  }

  describe "a town (town/1, pure)" do
    test "the name is the geocoder's own fields, each said once, and the point is the placemark's" do
      assert AppleMaps.town(@placemark) ==
               {:ok,
                %{
                  name: "Vessmark, Ostrel, Varonia",
                  latitude: 41.2031,
                  longitude: -8.4417,
                  radius_meters: 6_413
                }}
    end

    test "a part equal to the one before it, in any case, is dropped; a blank one too" do
      same = %{@placemark | "administrative_area" => "VESSMARK", "locality" => " "}
      assert {:ok, %{name: "Vessmark, Varonia"}} = AppleMaps.town(same)

      misread = %{@placemark | "name" => "Brisa", "locality" => "Kestrin"}
      assert {:ok, %{name: "Brisa, Kestrin, Ostrel, Varonia"}} = AppleMaps.town(misread)

      unnamed = Map.delete(@placemark, "name")
      assert {:ok, %{name: "Vessmark, Ostrel, Varonia"}} = AppleMaps.town(unnamed)
    end

    test "the radius is the geocoder's own, rounded and at least 1 m" do
      assert {:ok, %{radius_meters: 1}} = AppleMaps.town(%{@placemark | "radius_meters" => 0.2})

      assert {:ok, %{radius_meters: 1_273_000}} =
               AppleMaps.town(%{@placemark | "radius_meters" => 1_273_000.4})
    end

    test "a placemark with neither a locality nor an administrative area is no town" do
      country = Map.drop(@placemark, ["locality", "administrative_area"])
      assert {:error, "not_a_town: " <> _words} = AppleMaps.town(country)

      assert {:ok, %{name: "Ostrel, Varonia"}} =
               AppleMaps.town(Map.drop(@placemark, ["name", "locality"]))
    end

    test "a placemark with no region of its own is no town: no radius is invented" do
      assert {:error, "not_a_town: " <> _words} =
               AppleMaps.town(Map.delete(@placemark, "radius_meters"))
    end

    # An ocean or a continent is no town, kept as none, so it leaves the
    # placer's window rather than being asked on every run.
    test "a region wider than any town's, or a country with one, is no town, never a changed parser" do
      assert {:error, "not_a_town: " <> _words} =
               AppleMaps.town(%{@placemark | "radius_meters" => 30_000_000})

      country =
        @placemark
        |> Map.drop(["locality", "administrative_area"])
        |> Map.put("radius_meters", 30_000_000)

      assert {:error, "not_a_town: " <> _words} = AppleMaps.town(country)
    end

    test "a name of nothing but control characters is no town" do
      blank = %{
        "locality" => "\u0090",
        "latitude" => 41.2031,
        "longitude" => -8.4417,
        "radius_meters" => 6_412.7
      }

      assert {:error, "not_a_town: " <> _words} = AppleMaps.town(blank)
    end

    test "a name is sanitized and cut to 120 bytes on a character boundary" do
      long = String.duplicate("Ostrelândia ", 20)
      assert {:ok, %{name: name}} = AppleMaps.town(%{@placemark | "administrative_area" => long})
      assert byte_size(name) <= 120 and String.valid?(name)
      assert String.starts_with?(name, "Vessmark, Ostrelândia")

      # No control character: the wire's reserve for a town counts on it.
      control = %{@placemark | "country" => "Varo\u0001nia\u007F"}
      assert {:ok, %{name: "Vessmark, Ostrel, Varonia"}} = AppleMaps.town(control)

      tagged = %{@placemark | "name" => "<b>Vessmark</b>", "locality" => nil}
      assert {:ok, %{name: "Vessmark, Ostrel, Varonia"}} = AppleMaps.town(tagged)
    end

    test "a field of an unexpected type, or a point out of range, is a changed parser" do
      for broken <- [
            %{@placemark | "latitude" => "41.2"},
            %{@placemark | "latitude" => 91},
            Map.delete(@placemark, "longitude"),
            %{@placemark | "country" => 7},
            %{@placemark | "radius_meters" => -3},
            %{@placemark | "radius_meters" => "6 km"},
            "Vessmark"
          ] do
        assert {:error, "parser_changed: " <> _detail} = AppleMaps.town(broken),
               "#{inspect(broken)} was read as a town"
      end
    end
  end

  describe "the geocode request" do
    test "a near travels alone as one geocode line on stdin, and its placemark is the town",
         ctx do
      helper = fake_helper(ctx.dir, %{"placemark" => @placemark}, 0)

      assert {:ok, %{name: "Vessmark, Ostrel, Varonia", radius_meters: 6_413}, %{}} =
               AppleMaps.geocode("Vessmark, Ostrel, Varonia", helper_opts(helper))

      assert recorded_request(ctx.dir) == %{"geocode" => "Vessmark, Ostrel, Varonia"}
      assert recorded_args(ctx.dir) == []
    end

    test "a near the geocoder finds no place by is invalid_location, as a search's", ctx do
      words = %{"error" => %{"message" => "kCLErrorDomain 8: no result"}}
      helper = fake_helper(ctx.dir, words, 65)

      assert {:error, "invalid_location: Apple Maps found no place by that name" <> _, %{}} =
               AppleMaps.geocode("Vessmark", helper_opts(helper))
    end

    test "a placemark that is no town, or stdout that is no placemark, is an error", ctx do
      country = Map.drop(@placemark, ["locality", "administrative_area"])
      helper = fake_helper(ctx.dir, %{"placemark" => country}, 0)

      assert {:error, "not_a_town: " <> _words, %{}} =
               AppleMaps.geocode("Varonia", helper_opts(helper))

      for stdout <- ["not json", %{"places" => []}, %{"placemark" => "Vessmark"}] do
        helper = fake_helper(ctx.dir, stdout, 0)

        assert {:error, "parser_changed: " <> _detail, %{}} =
                 AppleMaps.geocode("Vessmark", helper_opts(helper))
      end
    end
  end

  # -- helpers ---------------------------------------------------------------

  defp named, do: %{query: "tacos", anchor: {:location, "Suwanee, GA"}, count: 5}

  defp helper_opts(helper, opts \\ []), do: Keyword.merge([helper_path: helper], opts)

  # A shell script standing in for the helper: it records its argv and the one
  # request line it reads, prints the canned stdout and exits with `status`.
  defp fake_helper(dir, stdout, status) do
    path = Path.join(dir, "fermix-maps")
    out = Path.join(dir, "stdout")
    File.write!(out, if(is_binary(stdout), do: stdout, else: Jason.encode!(stdout)))

    File.write!(path, """
    #!/bin/sh
    printf '%s\\n' "$@" > '#{Path.join(dir, "args")}'
    IFS= read -r line
    printf '%s\\n' "$line" > '#{Path.join(dir, "request")}'
    cat '#{out}'
    exit #{status}
    """)

    File.chmod!(path, 0o755)
    path
  end

  defp recorded_request(dir), do: dir |> Path.join("request") |> File.read!() |> Jason.decode!()

  defp recorded_args(dir),
    do: dir |> Path.join("args") |> File.read!() |> String.split("\n", trim: true)

  # `kill -0` answers whether the pid still names a process. A bounded look,
  # since the kernel reaps the killed group on its own schedule.
  defp gone_by?(os_pid, deadline) do
    cond do
      not alive?(os_pid) ->
        true

      System.monotonic_time(:millisecond) > deadline ->
        false

      true ->
        # sleep: the interval between two looks at a pid the kernel has not reaped yet
        Process.sleep(25)
        gone_by?(os_pid, deadline)
    end
  end

  # The helper writes its pid once it runs. A bounded look, since it starts
  # on the kernel's schedule.
  defp written_by?(path, deadline) do
    cond do
      File.exists?(path) ->
        true

      System.monotonic_time(:millisecond) > deadline ->
        false

      true ->
        # sleep: the interval between two looks for a file the helper has not written yet
        Process.sleep(25)
        written_by?(path, deadline)
    end
  end

  # A port closes once its helper is killed or it is closed. A bounded look.
  defp closed_by?(port, deadline) do
    cond do
      Port.info(port) == nil ->
        true

      System.monotonic_time(:millisecond) > deadline ->
        false

      true ->
        # sleep: the interval between two looks at a port the runtime has not closed yet
        Process.sleep(25)
        closed_by?(port, deadline)
    end
  end

  # A helper a failing run left behind holds the test's stderr open: it goes,
  # and only while its pid still names the stand-in's sleep.
  defp kill_leftover(os_pid) do
    case System.cmd("ps", ["-p", os_pid, "-o", "command="], stderr_to_stdout: true) do
      {"sleep 3600\n", 0} -> System.cmd("kill", ["-9", os_pid], stderr_to_stdout: true)
      _gone -> :ok
    end
  end

  defp alive?(os_pid) do
    {_out, status} = System.cmd("kill", ["-0", os_pid], stderr_to_stdout: true)
    status == 0
  end
end
