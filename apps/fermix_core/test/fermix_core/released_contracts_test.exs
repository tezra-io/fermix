defmodule FermixCore.ReleasedContractsTest do
  @moduledoc """
  An app that has not updated still works against this engine: for every
  release with a snapshot (`FermixTestSupport.ReleasedContracts`), its
  management, companion and Realtime contracts still hold here. The phone and computer
  protocol's half is `FermixChannels.Mobile.ReleasedContractsTest`, beside its
  decoder.
  """

  use ExUnit.Case, async: true

  alias FermixCore.Companion.Protocol, as: Companion
  alias FermixCore.Management.Protocol, as: Management
  alias FermixCore.Realtime.Config
  alias FermixCore.Realtime.Protocol, as: Realtime
  alias FermixTestSupport.ReleasedContracts

  @priv Application.app_dir(:fermix_core, "priv")

  test "at least one release is held, each its own bytes" do
    releases = ReleasedContracts.releases()
    assert releases != [], "no released contract is held, so nothing here checks anything"

    for release <- releases,
        do: assert(ReleasedContracts.provenance_errors(release) == [], release)
  end

  describe "management" do
    test "a released app's version is inside this engine's window" do
      {minimum, maximum} = Management.supported_version_range()

      for release <- ReleasedContracts.releases() do
        version = version(release, "management")

        assert version in minimum..maximum,
               "#{release}'s apps speak management #{version}; this engine serves #{minimum} to #{maximum}"
      end
    end

    test "every method a released app can call is still served at its version" do
      for release <- ReleasedContracts.releases() do
        schema = ReleasedContracts.json(ReleasedContracts.dir(release), schema("management"))
        version = schema["x-protocol-version"]

        refused =
          for {method, minimum} <- Enum.sort(schema["x-method-minimum-versions"]),
              minimum <= version,
              not served?(method, version),
              do: method

        assert refused == [], "#{release}'s apps call these at #{version}: #{inspect(refused)}"
      end
    end

    test "every request a released app was built to send still decodes" do
      for release <- ReleasedContracts.releases(),
          record <-
            ReleasedContracts.jsonl(
              ReleasedContracts.dir(release),
              "management/fixtures/requests.jsonl"
            ) do
        assert {:ok, {:v1, request}} = Management.decode_request(Jason.encode!(record["frame"])),
               "#{release}'s #{record["name"]} no longer decodes"

        assert request.method == record["method"]
      end
    end

    test "every answer still carries what a released app reads" do
      current = management_samples(@priv)

      for release <- ReleasedContracts.releases() do
        root = ReleasedContracts.dir(release)
        released = management_samples(root)

        breaks =
          ReleasedContracts.shape_breaks(released, current, management_schema(root, released))

        assert breaks == [], "#{release}'s apps can no longer read:\n" <> Enum.join(breaks, "\n")
      end
    end
  end

  describe "realtime" do
    test "a released app's version is inside this engine's window" do
      {minimum, maximum} = Realtime.supported_version_range()

      for release <- ReleasedContracts.releases() do
        version = version(release, "realtime")

        assert version in minimum..maximum,
               "#{release}'s apps speak Realtime #{version}; this engine serves #{minimum} to #{maximum}"
      end
    end

    test "every event a released app was built to send still decodes" do
      config = Config.normalize([])

      for release <- ReleasedContracts.releases(),
          line <-
            ReleasedContracts.lines(
              ReleasedContracts.dir(release),
              "realtime/fixtures/client_events.jsonl"
            ) do
        assert {:ok, %{type: _type}} = Realtime.decode_client_event(line, config),
               "#{release}'s #{line} no longer decodes"
      end
    end

    test "every event still carries what a released app reads" do
      current = realtime_samples(@priv)

      for release <- ReleasedContracts.releases() do
        root = ReleasedContracts.dir(release)
        schema = ReleasedContracts.event_schema(root, "realtime", "type")
        breaks = ReleasedContracts.shape_breaks(realtime_samples(root), current, schema)

        assert breaks == [], "#{release}'s apps can no longer read:\n" <> Enum.join(breaks, "\n")
      end
    end
  end

  test "released desktop and phone companion channels keep their versions, frames and shapes" do
    releases = Enum.filter(ReleasedContracts.releases(), &has_companion?/1)
    assert releases != []

    for release <- releases do
      root = ReleasedContracts.dir(release)
      contract = ReleasedContracts.event_schema(root, "companion", "type")
      %{"min" => low, "max" => high} = contract.document["x-supported-version-range"]

      for version <- low..high do
        assert {:ok, ^version} = Companion.negotiate(version)
      end

      for line <- ReleasedContracts.lines(root, "companion/fixtures/client_events.jsonl") do
        assert {:ok, _} = Companion.decode_client_event(line), "#{release} rejected #{line}"
      end

      assert [] =
               ReleasedContracts.shape_breaks(
                 companion_samples(root),
                 companion_samples(@priv),
                 contract
               )
    end
  end

  # Older immutable snapshots predate the companion export.
  defp has_companion?(tag) do
    File.regular?(Path.join(ReleasedContracts.dir(tag), schema("companion")))
  end

  defp companion_samples(root) do
    for event <- ReleasedContracts.jsonl(root, "companion/fixtures/server_events.jsonl") do
      {Map.fetch!(event, "type"), event}
    end
  end

  describe "the comparison" do
    # A schema that places no kind, so every null is held to the goldens alone.
    @no_schema %{document: %{}, roots: %{}}

    # A release's schema in the shapes its management schema states null with:
    # a `$ref` or null, a type list, an enum holding null, a list's elements and
    # a map keyed by name.
    @schema %{
      document: %{
        "$defs" => %{
          "status_get_result" => %{
            "type" => "object",
            "properties" => %{
              "call" => %{"oneOf" => [%{"$ref" => "#/$defs/call"}, %{"type" => "null"}]},
              "note" => %{"type" => ["string", "null"]},
              "tone" => %{"enum" => ["calm", nil]},
              "mood" => %{"type" => ["string", "null"], "enum" => ["calm"]},
              "rows" => %{"type" => "array", "items" => %{"$ref" => "#/$defs/row"}},
              "spend" => %{
                "type" => "object",
                "additionalProperties" => %{"type" => ["number", "null"]}
              },
              "summary" => %{
                "type" => "object",
                "properties" => %{"state" => %{"type" => "string"}}
              }
            }
          },
          "call" => %{"type" => "object", "properties" => %{"id" => %{"type" => "string"}}},
          "row" => %{
            "type" => "object",
            "properties" => %{"label" => %{"type" => ["string", "null"]}}
          }
        }
      },
      roots: %{"status.get" => "#/$defs/status_get_result"}
    }

    test "null is no break where the release's own schema says the field may be null" do
      shown = %{
        "call" => %{"id" => "call-7"},
        "note" => "on hold",
        "tone" => "calm",
        "rows" => [%{"label" => "Ready"}],
        "spend" => %{"model-1.5" => 0.25}
      }

      idle = %{
        "call" => nil,
        "note" => nil,
        "tone" => nil,
        "rows" => [%{"label" => nil}],
        "spend" => %{"model-1.5" => nil}
      }

      assert ReleasedContracts.shape_breaks(
               [{"status.get", shown}],
               [{"status.get", shown}, {"status.get", idle}],
               @schema
             ) == []
    end

    test "null is a break where the release's schema does not say the field may be null" do
      released = [
        {"status.get",
         %{
           "call" => %{"id" => "call-7"},
           "mood" => "calm",
           "summary" => %{"state" => "ready"},
           "extra" => "kept"
         }},
        {"status.list", %{"next" => "page-2"}}
      ]

      current = [
        {"status.get",
         %{"call" => %{"id" => nil}, "mood" => nil, "summary" => nil, "extra" => nil}},
        {"status.list", %{"next" => nil}}
      ]

      assert ReleasedContracts.shape_breaks(released, current, @schema) == [
               "status.get $.call.id: now null, where the release showed string",
               "status.get $.extra: now null, where the release showed string",
               "status.get $.mood: now null, where the release showed string",
               "status.get $.summary: now null, where the release showed object",
               "status.get $.summary.state: gone",
               "status.list $.next: now null, where the release showed string"
             ]
    end

    test "a kind rooted at a definition the schema lacks fails loud" do
      schema = %{@schema | roots: %{"status.get" => "#/$defs/status_list_result"}}
      sample = [{"status.get", %{"note" => "on hold"}}]

      assert_raise KeyError, fn -> ReleasedContracts.shape_breaks(sample, sample, schema) end
    end

    test "a field the release showed that is gone is a break" do
      released = [{"overview.get", %{"health" => %{"state" => "ok", "since" => "2031-05-04"}}}]
      current = [{"overview.get", %{"health" => %{"state" => "ok"}}}]

      assert ReleasedContracts.shape_breaks(released, current, @no_schema) == [
               "overview.get $.health.since: gone"
             ]
    end

    test "a type the release never showed is a break, null included" do
      released = [{"job.get", %{"progress" => 3, "label" => "Installing"}}]

      current = [
        {"job.get", %{"progress" => "3", "label" => "Installing"}},
        {"job.get", %{"progress" => 4, "label" => nil}}
      ]

      assert ReleasedContracts.shape_breaks(released, current, @no_schema) == [
               "job.get $.label: now null, where the release showed string",
               "job.get $.progress: now string, where the release showed integer"
             ]
    end

    test "a kind no longer sent is a break" do
      assert ReleasedContracts.shape_breaks(
               [{"turn_done", %{"t" => "turn_done"}}],
               [],
               @no_schema
             ) == [
               "turn_done: no longer sent"
             ]
    end

    test "an element the release showed in a list is held as any field is" do
      released = [{"logs.query", %{"entries" => [%{"at" => "2031-05-04", "line" => "ready"}]}}]
      current = [{"logs.query", %{"entries" => [%{"line" => "ready"}]}}]

      assert ReleasedContracts.shape_breaks(released, current, @no_schema) == [
               "logs.query $.entries[].at: gone"
             ]
    end

    test "new fields, new kinds, a field only ever null and an integer for a number are no break" do
      released = [
        {"hello", %{"name" => "studio Mac", "note" => nil, "load" => 0.5, "tags" => []}}
      ]

      current = [
        {"hello",
         %{
           "name" => "studio Mac",
           "note" => "kept",
           "load" => 1,
           "tags" => [7],
           "region" => "loft"
         }},
        {"home.status", %{"state" => "ready"}}
      ]

      assert ReleasedContracts.shape_breaks(released, current, @no_schema) == []
    end
  end

  defp version(release, protocol),
    do:
      ReleasedContracts.json(ReleasedContracts.dir(release), schema(protocol))[
        "x-protocol-version"
      ]

  defp schema(protocol), do: "#{protocol}/protocol.schema.json"

  defp served?(method, version) do
    case Management.minimum_version(method) do
      {:ok, minimum} -> minimum <= version
      :error -> false
    end
  end

  defp management_samples(root) do
    results =
      for record <- ReleasedContracts.jsonl(root, "management/fixtures/success.jsonl"),
          do: {record["method"], record["response"]["result"]}

    errors =
      for record <- ReleasedContracts.jsonl(root, "management/fixtures/errors.jsonl"),
          do: {"error #{record["code"]}", record["response"]["error"]}

    results ++ errors
  end

  # A release's management schema, each kind rooted where it defines that
  # body: a method's result as `<method>_result`, an error as the error
  # envelope's `error`.
  defp management_schema(root, samples) do
    roots = Map.new(samples, fn {kind, _body} -> {kind, management_root(kind)} end)
    %{document: ReleasedContracts.json(root, schema("management")), roots: roots}
  end

  defp management_root("error " <> _code), do: "#/$defs/error/properties/error"
  defp management_root(method), do: "#/$defs/#{String.replace(method, ".", "_")}_result"

  defp realtime_samples(root) do
    for event <- ReleasedContracts.jsonl(root, "realtime/fixtures/server_events.jsonl"),
        do: {event["type"], event}
  end
end
