defmodule FermixCore.Setup.SettingsGenerationTest do
  use ExUnit.Case, async: true

  alias FermixCore.Harness.Config, as: HarnessConfig
  alias FermixCore.Home.Archive.ConfigText
  alias FermixCore.Setup.SettingsGeneration
  alias FermixCore.Setup.SettingsRegistry

  # The checked-in copy of the registry, beside the generation it belongs to.
  @snapshot Path.expand("../../fixtures/settings/registry.json", __DIR__)

  @registry %{
    ["fermix_core", "agent"] => ["name", "provider"],
    ["fermix_core", "settings"] => ["generation"],
    ["fermix_core", "providers", "*"] => ["default_model"],
    ["mcp"] => :any
  }

  describe "stamp/1" do
    test "a file with none is generation 0" do
      assert SettingsGeneration.stamp(%{}) == 0
      assert SettingsGeneration.stamp(%{"fermix_core" => %{"agent" => %{}}}) == 0
    end

    test "a stamp that is not a whole number is refused by name" do
      assert_raise ArgumentError, ~r/\[fermix_core.settings\] generation .*"two"/, fn ->
        SettingsGeneration.stamp(stamped_document("two"))
      end

      assert_raise ArgumentError, ~r/generation is not a whole number: -1/, fn ->
        SettingsGeneration.stamp(stamped_document(-1))
      end
    end
  end

  describe "known/3" do
    test "a file at or below the generation is read whole, so its validators still refuse a typo" do
      document = put_in(newer_document(), ["fermix_core", "settings", "generation"], 2)
      assert SettingsGeneration.known(document, 2, @registry) == {document, []}
    end

    test "a newer file loses every key and table the registry does not hold" do
      {known, left} = SettingsGeneration.known(newer_document(), 2, @registry)

      assert known == %{
               "fermix_core" => %{
                 "settings" => %{"generation" => 3},
                 "agent" => %{"name" => "Juniper"},
                 "providers" => %{"orchard" => %{"default_model" => "orchard-large"}}
               },
               "mcp" => %{"servers" => %{"lantern" => %{"command" => "lantern-mcp"}}}
             }

      assert left == [
               {:key, ["fermix_core", "agent"], "lantern"},
               {:table, ["fermix_core", "orchard_newer"]},
               {:key, ["fermix_core", "providers", "orchard"], "shade"},
               {:key, [], "loose"}
             ]
    end
  end

  describe "notice/3" do
    test "names nothing when nothing was left out" do
      assert SettingsGeneration.notice("config.toml", 3, []) == nil
    end

    test "names the file, both generations and each entry left out" do
      {_known, left} = SettingsGeneration.known(newer_document(), 2, @registry)

      assert SettingsGeneration.notice("config.toml", 3, left) ==
               "config.toml was saved by a newer Fermix (settings generation 3; this one knows " <>
                 "#{SettingsGeneration.generation()}). It runs without these settings and keeps " <>
                 "them in the file: [fermix_core.agent] lantern, [fermix_core.orchard_newer], " <>
                 "[fermix_core.providers.orchard] shade, loose."
    end
  end

  describe "carried/5" do
    test "puts back each newer key and table verbatim and keeps the newer stamp" do
      rendered = """
      [fermix_core.agent]
      name = "Rowan"
      """

      carried =
        SettingsGeneration.carried(rendered, newer_text(), newer_document(), 2, @registry)

      assert ConfigText.value(carried, "", "loose") == {:ok, "1"}
      assert ConfigText.value(carried, "fermix_core.agent", "name") == {:ok, ~s("Rowan")}
      assert ConfigText.value(carried, "fermix_core.agent", "lantern") == {:ok, ~s("kept")}

      assert ConfigText.value(carried, "fermix_core.providers.orchard", "shade") ==
               {:ok, ~s("deep")}

      assert carried |> ConfigText.tables("fermix_core.orchard_newer") |> Enum.map(&String.trim/1) ==
               [
                 "[fermix_core.orchard_newer]\nrows = 3",
                 "[fermix_core.orchard_newer.beds]\nwide = true"
               ]

      assert ConfigText.value(carried, "fermix_core.settings", "generation") == {:ok, "3"}
    end

    test "never turns back a key the render sets, and never repeats a table it renders" do
      rendered = """
      [fermix_core.agent]
      name = "Rowan"
      lantern = "rendered"

      [fermix_core.orchard_newer]
      rows = 9
      """

      carried =
        SettingsGeneration.carried(rendered, newer_text(), newer_document(), 2, @registry)

      assert ConfigText.value(carried, "fermix_core.agent", "lantern") == {:ok, ~s("rendered")}
      assert carried |> ConfigText.tables("fermix_core.orchard_newer") |> length() == 1
      assert ConfigText.value(carried, "fermix_core.orchard_newer", "rows") == {:ok, "9"}
    end

    # A newer key written by hand over several lines, as a multi-line string
    # or an array, comes back whole; the decoder reads only its first line.
    test "puts back a newer key written over several lines whole, string and array alike" do
      previous = ~S'''
      [fermix_core.settings]
      generation = 3

      [fermix_core.agent]
      name = "Juniper"
      lantern = """
      first line
      [looks.like.a.header]
      """
      rows = [
        "north",  # a comment
        "south",
      ]
      '''

      old = %{
        "fermix_core" => %{
          "settings" => %{"generation" => 3},
          "agent" => %{"name" => "Juniper", "lantern" => ~s("), "rows" => "["}
        }
      }

      carried =
        SettingsGeneration.carried(
          "[fermix_core.agent]\nname = \"Rowan\"\n",
          previous,
          old,
          2,
          @registry
        )

      assert ConfigText.value(carried, "fermix_core.agent", "lantern") ==
               ConfigText.value(previous, "fermix_core.agent", "lantern")

      assert ConfigText.value(carried, "fermix_core.agent", "rows") ==
               ConfigText.value(previous, "fermix_core.agent", "rows")

      assert carried =~ ~s(lantern = """\nfirst line\n[looks.like.a.header]\n"""\n)
      assert carried =~ ~s(rows = [\n  "north",  # a comment\n  "south",\n]\n)
      assert ConfigText.tables(carried, "looks.like.a.header") == []
    end

    test "a file of this build's own is only stamped, as its first table" do
      rendered = "# Managed by Fermix\n\n[fermix_core.agent]\nname = \"Rowan\"\n"
      own = put_in(newer_document(), ["fermix_core", "settings", "generation"], 1)

      assert SettingsGeneration.carried(rendered, newer_text(), own, 2, @registry) ==
               "# Managed by Fermix\n\n[fermix_core.settings]\ngeneration = 2\n\n" <>
                 "[fermix_core.agent]\nname = \"Rowan\"\n"
    end
  end

  # A value a guard refuses is, in a newer file, what an unknown key is: the
  # engine runs without it, names it once and puts it back on save. In a file
  # of this build's own the guard still refuses it.
  describe "values a guard refuses" do
    @values %{
      ["fermix_core", "agent"] => %{"provider" => {:exact, ["anthropic", "openai"]}},
      ["fermix_core", "transcription"] => %{"backend" => {:folded, ["", "whisper"]}}
    }

    test "a newer file runs without a value its guard refuses, and names it with its value" do
      document = %{
        "fermix_core" => %{
          "settings" => %{"generation" => 3},
          "agent" => %{"name" => "Juniper", "provider" => "orchard"},
          "transcription" => %{"backend" => " Whisper "}
        }
      }

      registry = Map.put(@registry, ["fermix_core", "transcription"], ["backend"])
      {known, left} = SettingsGeneration.known(document, 2, registry, @values)

      assert left == [{:value, ["fermix_core", "agent"], "provider", "orchard"}]
      assert known["fermix_core"]["agent"] == %{"name" => "Juniper"}
      assert known["fermix_core"]["transcription"] == %{"backend" => " Whisper "}

      assert SettingsGeneration.notice("config.toml", 3, left) =~
               ~s(keeps them in the file: [fermix_core.agent] provider = "orchard".)

      own = put_in(document, ["fermix_core", "settings", "generation"], 2)
      assert SettingsGeneration.known(own, 2, registry, @values) == {own, []}
    end

    test "a save puts the refused value back where the render has none, and keeps a chosen one" do
      previous = """
      [fermix_core.settings]
      generation = 3

      [fermix_core.agent]
      name = "Juniper"
      provider = "orchard"
      """

      old = %{
        "fermix_core" => %{
          "settings" => %{"generation" => 3},
          "agent" => %{"name" => "Juniper", "provider" => "orchard"}
        }
      }

      rendered = "[fermix_core.agent]\nname = \"Juniper\"\n"
      carried = SettingsGeneration.carried(rendered, previous, old, 2, @registry, @values)
      assert ConfigText.value(carried, "fermix_core.agent", "provider") == {:ok, ~s("orchard")}

      chosen = rendered <> "provider = \"openai\"\n"
      carried = SettingsGeneration.carried(chosen, previous, old, 2, @registry, @values)
      assert ConfigText.value(carried, "fermix_core.agent", "provider") == {:ok, ~s("openai")}
    end
  end

  describe "stamped/3" do
    test "writes the larger of the build's generation and the file's, every other line kept" do
      text = "# kept\n[fermix_core.agent]\nname = \"Rowan\"\n"
      assert String.starts_with?(SettingsGeneration.stamped(text, %{}, 2), text)

      assert text |> SettingsGeneration.stamped(stamped_document(5), 2) |> stamp_of() == "5"
      assert text |> SettingsGeneration.stamped(stamped_document(1), 2) |> stamp_of() == "2"
      assert text |> SettingsGeneration.stamped(%{}, 2) |> stamp_of() == "2"
    end
  end

  # Code's own keys: a machine file this build writes with them is stamped
  # above the generation before Code, so a build of that generation runs
  # without them instead of refusing the file as a typo.
  test "a build of the generation before Code runs without Code's keys rather than refusing them" do
    before =
      SettingsRegistry.tables("machine.toml")
      |> Map.update!(["fermix_core", "harness"], &(&1 -- ["code_briefs"]))
      |> Map.update!(["fermix_core", "computer"], &(&1 -- ["coding"]))

    document = %{
      "fermix_core" => %{
        "settings" => %{"generation" => SettingsGeneration.generation()},
        "harness" => %{"approved" => true, "code_briefs" => true},
        "computer" => %{"enabled" => true, "coding" => true}
      }
    }

    {known, left} = SettingsGeneration.known(document, 1, before)

    assert left == [
             {:key, ["fermix_core", "computer"], "coding"},
             {:key, ["fermix_core", "harness"], "code_briefs"}
           ]

    assert known["fermix_core"]["harness"] == %{"approved" => true}
    assert known["fermix_core"]["computer"] == %{"enabled" => true}
  end

  # Each file has its own registry, split as `MachineFile` places the
  # settings: a key moved from one file to the other moves both.
  describe "tables/1" do
    test "machine.toml holds its own tables and keys, and config.toml every other" do
      config = SettingsRegistry.tables("config.toml")
      machine = SettingsRegistry.tables("machine.toml")
      harness = ["fermix_core", "harness"]
      machine_keys = Enum.map(HarnessConfig.machine_keys(), &Atom.to_string/1)

      assert machine[harness] == Enum.sort(machine_keys)
      assert config[harness] -- machine_keys == config[harness]
      assert "default_vendor" in config[harness]

      assert Map.has_key?(machine, ["fermix_core", "computer"])
      refute Map.has_key?(config, ["fermix_core", "computer"])
      assert Map.has_key?(machine, ["sandbox", "commands", "*"])
      refute Map.has_key?(config, ["sandbox"])
      assert Map.has_key?(config, ["fermix_core", "agent"])
      refute Map.has_key?(machine, ["fermix_core", "agent"])
      refute Map.has_key?(config, ["fermix_core", "browser"])

      assert machine[["fermix_core", "plugins"]] == ["dev_local"]
      refute "dev_local" in config[["fermix_core", "plugins"]]

      history = ["fermix_core", "computer_history"]
      assert machine[history] == ["apps", "enabled", "sites", "summarizer"]
      assert config[history] == ["remote_summaries", "sites", "summarizer"]

      for registry <- [config, machine],
          do: assert(registry[["fermix_core", "settings"]] == ["generation"])
    end
  end

  # The gate that keeps the generation honest: a key or table added to or
  # removed from a section's own list changes the registry, and an older
  # build would then refuse a file this one writes, or read a newer file's
  # key as its own, unless the generation moves with it.
  test "the registry is the one this generation was released with" do
    registry =
      Jason.OrderedObject.new(
        for file <- SettingsRegistry.files(),
            do: {file, registry_json(SettingsRegistry.tables(file))}
      )

    values =
      Jason.OrderedObject.new(
        for file <- SettingsRegistry.files(),
            do: {file, values_json(SettingsRegistry.values(file))}
      )

    snapshot = @snapshot |> File.read!() |> Jason.decode!()

    assert snapshot == %{
             "generation" => SettingsGeneration.generation(),
             "files" => Jason.decode!(Jason.encode!(registry)),
             "values" => Jason.decode!(Jason.encode!(values))
           },
           """
           The settings registry changed without the settings generation.
           Raise @generation in FermixCore.Setup.SettingsGeneration by one, then write
           #{Path.relative_to_cwd(@snapshot)} again with:

           #{Jason.encode!(Jason.OrderedObject.new([{"generation", SettingsGeneration.generation() + 1}, {"files", registry}, {"values", values}]), pretty: true)}
           """
  end

  defp registry_json(tables) do
    tables
    |> Enum.map(fn {path, keys} -> {Enum.join(path, "."), keys_json(keys)} end)
    |> Enum.sort()
    |> Jason.OrderedObject.new()
  end

  defp values_json(values) do
    values
    |> Enum.map(fn {path, domains} ->
      {Enum.join(path, "."),
       domains
       |> Enum.map(fn {key, {kind, accepted}} -> {key, %{Atom.to_string(kind) => accepted}} end)
       |> Enum.sort()
       |> Jason.OrderedObject.new()}
    end)
    |> Enum.sort()
    |> Jason.OrderedObject.new()
  end

  defp keys_json(:any), do: "any"
  defp keys_json(keys), do: keys

  defp stamp_of(text) do
    {:ok, raw} = ConfigText.value(text, "fermix_core.settings", "generation")
    raw
  end

  defp stamped_document(generation),
    do: %{"fermix_core" => %{"settings" => %{"generation" => generation}}}

  # `newer_text/0` decoded, as `ConfigStore` decodes it.
  defp newer_document do
    %{
      "loose" => 1,
      "fermix_core" => %{
        "settings" => %{"generation" => 3},
        "agent" => %{"name" => "Juniper", "lantern" => "kept"},
        "providers" => %{"orchard" => %{"default_model" => "orchard-large", "shade" => "deep"}},
        "orchard_newer" => %{"rows" => 3, "beds" => %{"wide" => true}}
      },
      "mcp" => %{"servers" => %{"lantern" => %{"command" => "lantern-mcp"}}}
    }
  end

  defp newer_text do
    """
    loose = 1

    [fermix_core.settings]
    generation = 3

    [fermix_core.agent]
    name = "Juniper"
    lantern = "kept"

    [fermix_core.providers.orchard]
    default_model = "orchard-large"
    shade = "deep"

    [fermix_core.orchard_newer]
    rows = 3

    [fermix_core.orchard_newer.beds]
    wide = true

    [mcp.servers.lantern]
    command = "lantern-mcp"
    """
  end
end
