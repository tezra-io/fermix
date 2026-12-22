defmodule FermixCore.Setup.SettingsGenerationTest do
  use ExUnit.Case, async: true

  alias FermixCore.Harness.Config, as: HarnessConfig
  alias FermixCore.Home.Archive.ConfigText
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Setup.SettingsGeneration
  alias FermixCore.Setup.SettingsRegistry

  # The checked-in copy of the registry, beside the generation it belongs to,
  # and the copy each released generation shipped with, by its number.
  @snapshot Path.expand("../../fixtures/settings/registry.json", __DIR__)
  @released Path.expand("../../fixtures/settings/released.json", __DIR__)

  @registry %{
    ["fermix_core", "agent"] => ["name", "provider"],
    ["fermix_core", "settings"] => ["generation", "requires"],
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
        SettingsGeneration.carried(
          rendered,
          newer_text(),
          newer_document(),
          &unread_baseline/0,
          2,
          @registry
        )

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
        SettingsGeneration.carried(
          rendered,
          newer_text(),
          newer_document(),
          &unread_baseline/0,
          2,
          @registry
        )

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
          &unread_baseline/0,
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

      assert SettingsGeneration.carried(
               rendered,
               newer_text(),
               own,
               &unread_baseline/0,
               2,
               @registry
             ) ==
               "# Managed by Fermix\n\n[fermix_core.settings]\ngeneration = 2\n\n" <>
                 "[fermix_core.agent]\nname = \"Rowan\"\n"
    end
  end

  # A value a guard refuses is, in a newer file, what an unknown key is: the
  # engine runs without it, and without every key its guard withholds beside
  # it, names them once and puts them back on save. In a file of this
  # build's own the guard still refuses it.
  describe "values a guard refuses" do
    @guards %{
      ["fermix_core", "agent"] => [
        {["provider"], %{"provider" => {:exact, ["anthropic", "openai"]}}}
      ],
      ["fermix_core", "transcription"] => [
        {["backend"], %{"backend" => {:folded, ["", "whisper"]}}}
      ]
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
      {known, left} = SettingsGeneration.known(document, 2, registry, @guards)

      assert left == [
               {:values, ["fermix_core", "agent"], ["provider"], [{"provider", "orchard"}], []}
             ]

      assert known["fermix_core"]["agent"] == %{"name" => "Juniper"}
      assert known["fermix_core"]["transcription"] == %{"backend" => " Whisper "}

      assert SettingsGeneration.notice("config.toml", 3, left) =~
               ~s(keeps them in the file: [fermix_core.agent] provider = "orchard".)

      own = put_in(document, ["fermix_core", "settings", "generation"], 2)
      assert SettingsGeneration.known(own, 2, registry, @guards) == {own, []}
    end

    test "a save puts the refused value back where the render has none, and keeps a chosen one" do
      rendered = "[fermix_core.agent]\nname = \"Juniper\"\n"
      carried = carried_agent(rendered, rendered)
      assert ConfigText.value(carried, "fermix_core.agent", "provider") == {:ok, ~s("orchard")}

      chosen = rendered <> "provider = \"openai\"\n"
      carried = carried_agent(chosen, rendered)
      assert ConfigText.value(carried, "fermix_core.agent", "provider") == {:ok, ~s("openai")}
    end

    # A renderer that always writes the key writes this build's default for
    # it: the newer value wins over that, and a value chosen on this build,
    # rendered otherwise than the file unchanged is, wins over the newer one.
    test "a save puts the refused value back over the default the render wrote for it" do
      unchanged = "[fermix_core.agent]\nname = \"Juniper\"\nprovider = \"anthropic\"\n"
      carried = carried_agent(unchanged, unchanged)
      assert ConfigText.value(carried, "fermix_core.agent", "provider") == {:ok, ~s("orchard")}

      chosen = String.replace(unchanged, "anthropic", "openai")
      carried = carried_agent(chosen, unchanged)
      assert ConfigText.value(carried, "fermix_core.agent", "provider") == {:ok, ~s("openai")}
    end

    # A list is withheld whole when one of its items is refused: a partial
    # list would be a second behaviour.
    test "a list holding one refused item is withheld whole" do
      path = ["fermix_core", "history"]
      registry = Map.put(@registry, path, ["grants"])
      guards = %{path => [{["grants"], %{"grants" => {:each, {:exact, ["openai", "xai"]}}}}]}

      document = %{
        "fermix_core" => %{
          "settings" => %{"generation" => 3},
          "history" => %{"grants" => ["openai", "orchard"]}
        }
      }

      {known, left} = SettingsGeneration.known(document, 2, registry, guards)
      assert left == [{:values, path, ["grants"], [{"grants", ["openai", "orchard"]}], []}]
      assert known["fermix_core"]["history"] == %{}

      accepted = put_in(document, ["fermix_core", "history", "grants"], ["xai", "openai"])
      assert SettingsGeneration.known(accepted, 2, registry, guards) == {accepted, []}

      own = put_in(document, ["fermix_core", "settings", "generation"], 2)
      assert SettingsGeneration.known(own, 2, registry, guards) == {own, []}
    end

    # A key checked against another of its table takes the domain that key's
    # value picks, its default's when absent; a value it names no domain for
    # accepts nothing, and `:any` accepts every value.
    test "a domain another key picks checks the value against that key's, or its default's" do
      path = ["fermix_core", "voice"]
      registry = Map.put(@registry, path, ["engine", "note", "voice"])

      guards = %{
        path => [
          {["voice"],
           %{"voice" => {:by, "engine", "lark", %{"lark" => {:exact, ["reed"]}, "heron" => :any}}}}
        ]
      }

      left = fn voice ->
        document = %{"fermix_core" => %{"settings" => %{"generation" => 3}, "voice" => voice}}
        document |> SettingsGeneration.known(2, registry, guards) |> elem(1)
      end

      assert left.(%{"voice" => "reed"}) == []
      assert left.(%{"engine" => "heron", "voice" => "anything"}) == []
      assert [{:values, ^path, ["voice"], [{"voice", "wren"}], []}] = left.(%{"voice" => "wren"})

      assert [{:values, ^path, ["voice"], [{"voice", "reed"}], []}] =
               left.(%{"engine" => "orchard", "voice" => "reed"})
    end

    # A table that cannot run without the value is withheld whole, named
    # once, with no key of its own this build does not know named beside it,
    # and put back whole where the render has none; its siblings stay.
    test "a guard on a table withholds the table whole, under any name a wildcard matches" do
      registry = Map.put(@registry, ["fermix_core", "sources", "*"], ["kind", "url"])

      guards = %{
        ["fermix_core", "sources", "*"] => [{:table, %{"kind" => {:exact, ["feed"]}}}]
      }

      document = %{
        "fermix_core" => %{
          "settings" => %{"generation" => 3},
          "sources" => %{
            "orchard" => %{"kind" => "pigeon", "url" => "u", "lantern" => "kept"},
            "meadow" => %{"kind" => "feed", "url" => "m"}
          }
        }
      }

      {known, left} = SettingsGeneration.known(document, 2, registry, guards)
      assert left == [{:table, ["fermix_core", "sources", "orchard"]}]
      assert known["fermix_core"]["sources"] == %{"meadow" => %{"kind" => "feed", "url" => "m"}}

      own = put_in(document, ["fermix_core", "settings", "generation"], 2)
      assert SettingsGeneration.known(own, 2, registry, guards) == {own, []}

      previous = """
      [fermix_core.settings]
      generation = 3

      [fermix_core.sources.orchard]
      kind = "pigeon"
      url = "u"
      lantern = "kept"
      """

      rendered = "[fermix_core.sources.meadow]\nkind = \"feed\"\nurl = \"m\"\n"

      carried =
        SettingsGeneration.carried(
          rendered,
          previous,
          document,
          &unread_baseline/0,
          2,
          registry,
          guards
        )

      assert ConfigText.value(carried, "fermix_core.sources.orchard", "lantern") ==
               {:ok, ~s("kept")}

      assert ConfigText.value(carried, "fermix_core.sources.meadow", "kind") == {:ok, ~s("feed")}
      assert length(ConfigText.tables(carried, "fermix_core.sources.orchard")) == 1
    end

    # Keys checked against each other: one refused withholds them all, so
    # none is checked against a default it was not written for, and they
    # come back together, a key the newer file did not hold left out.
    test "keys one guard checks together are withheld, named and put back together" do
      path = ["fermix_core", "voice"]
      registry = Map.put(@registry, path, ["engine", "pace", "rate", "voice"])

      guards = %{
        path => [
          {["engine", "voice", "pace"],
           %{"engine" => {:exact, ["lark"]}, "voice" => {:exact, ["reed", "wren"]}}}
        ]
      }

      document = %{
        "fermix_core" => %{
          "settings" => %{"generation" => 3},
          "voice" => %{"engine" => "heron", "voice" => "reed", "rate" => 3}
        }
      }

      {known, left} = SettingsGeneration.known(document, 2, registry, guards)

      assert left == [
               {:values, path, ["engine", "pace", "voice"],
                [{"engine", "heron"}, {"voice", "reed"}], []}
             ]

      assert known["fermix_core"]["voice"] == %{"rate" => 3}

      assert SettingsGeneration.notice("config.toml", 3, left) =~
               ~s(keeps them in the file: [fermix_core.voice] engine = "heron", voice = "reed".)

      own = put_in(document, ["fermix_core", "settings", "generation"], 2)
      assert SettingsGeneration.known(own, 2, registry, guards) == {own, []}

      previous = """
      [fermix_core.settings]
      generation = 3

      [fermix_core.voice]
      engine = "heron"
      voice = "reed"
      rate = 3
      """

      unchanged = """
      [fermix_core.voice]
      engine = "lark"
      voice = "wren"
      pace = "slow"
      rate = 3
      """

      carry =
        &SettingsGeneration.carried(
          &1,
          previous,
          document,
          fn -> unchanged end,
          2,
          registry,
          guards
        )

      carried = carry.(unchanged)
      assert ConfigText.value(carried, "fermix_core.voice", "engine") == {:ok, ~s("heron")}
      assert ConfigText.value(carried, "fermix_core.voice", "voice") == {:ok, ~s("reed")}
      assert ConfigText.value(carried, "fermix_core.voice", "pace") == :absent
      assert ConfigText.value(carried, "fermix_core.voice", "rate") == {:ok, "3"}

      carried = carry.(String.replace(unchanged, "wren", "reed"))
      assert ConfigText.value(carried, "fermix_core.voice", "engine") == {:ok, ~s("lark")}
      assert ConfigText.value(carried, "fermix_core.voice", "pace") == {:ok, ~s("slow")}
    end

    # A guard whose default would widen what its section shares or where its
    # data goes names the section's switch: while it withholds, the section
    # runs with the switch off and the notice says so, and a save puts the
    # switch back with the keys, as the file held them, unless one of them
    # was chosen on this build.
    test "a guard naming its section's switch runs the section off while it withholds" do
      path = ["fermix_core", "voice"]
      registry = Map.put(@registry, path, ["enabled", "engine", "rate"])
      guards = %{path => [{["engine"], %{"engine" => {:exact, ["lark"]}}, %{"enabled" => false}}]}

      document = %{
        "fermix_core" => %{
          "settings" => %{"generation" => 3},
          "voice" => %{"enabled" => true, "engine" => "heron", "rate" => 3}
        }
      }

      {known, left} = SettingsGeneration.known(document, 2, registry, guards)
      assert left == [{:values, path, ["engine"], [{"engine", "heron"}], [{"enabled", false}]}]
      assert known["fermix_core"]["voice"] == %{"enabled" => false, "rate" => 3}

      assert SettingsGeneration.notice("config.toml", 3, left) =~
               ~s(keeps them in the file: [fermix_core.voice] engine = "heron" ) <>
                 "(the section is off until a Fermix that knows them)."

      own = put_in(document, ["fermix_core", "settings", "generation"], 2)
      assert SettingsGeneration.known(own, 2, registry, guards) == {own, []}

      previous = """
      [fermix_core.settings]
      generation = 3

      [fermix_core.voice]
      enabled = true
      engine = "heron"
      rate = 3
      """

      unchanged = "[fermix_core.voice]\nenabled = false\nengine = \"lark\"\nrate = 3\n"

      carry =
        &SettingsGeneration.carried(
          &1,
          previous,
          document,
          fn -> unchanged end,
          2,
          registry,
          guards
        )

      carried = carry.(unchanged)
      assert ConfigText.value(carried, "fermix_core.voice", "enabled") == {:ok, "true"}
      assert ConfigText.value(carried, "fermix_core.voice", "engine") == {:ok, ~s("heron")}

      carried = carry.(String.replace(unchanged, "false", "true"))
      assert ConfigText.value(carried, "fermix_core.voice", "enabled") == {:ok, "true"}
      assert ConfigText.value(carried, "fermix_core.voice", "engine") == {:ok, ~s("lark")}
    end
  end

  # What a newer Fermix records beside the stamp for a key it declares: an
  # engine that does not know the key runs its section off, or stops.
  describe "the record of what a key requires" do
    @voice ["fermix_core", "voice"]
    @requires %{["fermix_core", "providers", "*"] => %{"primary" => {:refuse, [true]}}}

    test "a key this build does not know, recorded off, runs its section off" do
      document = recorded_voice([voice_entry("off", %{"switch" => "enabled"})])
      {known, left} = SettingsGeneration.known(document, 2, voice_registry())

      assert left == [{:off, @voice, "lantern", "enabled"}]
      assert known["fermix_core"]["voice"] == %{"enabled" => false, "rate" => 3}

      assert SettingsGeneration.notice("config.toml", 3, left) =~
               "keeps them in the file: [fermix_core.voice] lantern " <>
                 "(the section is off until a Fermix that knows it)."
    end

    test "a key recorded refuse, or off by a switch this build does not know, stops it" do
      for record <- [
            voice_entry("refuse"),
            voice_entry("off", %{"switch" => "shade"}),
            voice_entry("hush")
          ] do
        {_known, left} = SettingsGeneration.known(recorded_voice([record]), 2, voice_registry())
        assert left == [{:refuse, @voice, ["lantern"], [{"lantern", "wide"}]}], inspect(record)
      end
    end

    test "a newer file whose record says refuse stops the boot, naming the key" do
      newer = SettingsGeneration.generation() + 1

      document = %{
        "fermix_core" => %{
          "settings" => %{
            "generation" => newer,
            "requires" => [
              %{
                "path" => ["fermix_core", "providers", "orchard"],
                "key" => "primary",
                "action" => "refuse"
              }
            ]
          },
          "providers" => %{"orchard" => %{"primary" => true, "default_model" => "orchard-1"}}
        }
      }

      message =
        "config.toml was saved by a newer Fermix (settings generation #{newer}; this one " <>
          "knows #{SettingsGeneration.generation()}), and this one cannot run without " <>
          "[fermix_core.providers.orchard] primary = true. Go back to the newer Fermix; " <>
          "this one will not boot on the file as it is."

      assert_raise ArgumentError, message, fn ->
        SettingsGeneration.known(document, "config.toml")
      end
    end

    # A table's name may hold a dot or a space (a quoted TOML name a later
    # release or a user may write), so the record names a table by its path,
    # one string a segment, never by its name joined.
    test "a record for a table whose name holds a dot or a space reads back to that table" do
      for name <- ["or.chard", "or chard"] do
        path = ["fermix_core", "providers", name]

        document = %{
          "fermix_core" => %{
            "settings" => %{
              "generation" => 3,
              "requires" => [%{"path" => path, "key" => "primary", "action" => "refuse"}]
            },
            "providers" => %{name => %{"primary" => true}}
          }
        }

        {_known, left} = SettingsGeneration.known(document, 2, @registry)
        assert left == [{:refuse, path, ["primary"], [{"primary", true}]}], name
      end
    end

    test "a save writes the record as tables, read back to the same path, and again unchanged" do
      registry =
        Map.put(@registry, ["fermix_core", "providers", "*"], ["default_model", "primary"])

      path = ["fermix_core", "providers", "or chard"]

      text =
        SettingsGeneration.stamped(
          "[fermix_core.providers.or chard]\nprimary = true\n",
          %{},
          3,
          registry,
          @requires
        )

      assert record_of(text) ==
               {:ok,
                ~s([{path = ["fermix_core", "providers", "or chard"], key = "primary", ) <>
                  ~s(action = "refuse"}])}

      assert SettingsGeneration.stamped(text, ConfigStore.decode(text), 3, registry, @requires) ==
               text

      {_known, left} = SettingsGeneration.known(ConfigStore.decode(text), 2, @registry)
      assert left == [{:refuse, path, ["primary"], [{"primary", true}]}]
    end

    # This build's decoder splits a table header on every dot, quoted or not,
    # so a later release's `[fermix_core.providers."or.chard"]` reads here as
    # another table and the record's path finds nothing. A refusal whose key
    # this build cannot find is not run without: the newer Fermix saw the
    # key. An entry recorded off for a table it cannot see changes nothing.
    test "a recorded refusal this build cannot find in the file still stops it" do
      text = ~S"""
      [fermix_core.settings]
      generation = 3
      requires = [{path = ["fermix_core", "providers", "or.chard"], key = "primary", action = "refuse"}, {path = ["fermix_core", "voice", "or.chard"], key = "lantern", action = "off", switch = "enabled"}]

      [fermix_core.providers."or.chard"]
      primary = true
      """

      {_known, left} = SettingsGeneration.known(ConfigStore.decode(text), 2, @registry)
      unseen = {:refuse, ["fermix_core", "providers", "or.chard"], ["primary"], []}
      assert unseen in left
      assert Enum.filter(left, &match?({:refuse, _path, _keys, _pairs}, &1)) == [unseen]

      assert SettingsGeneration.notice("config.toml", 3, [unseen]) =~
               ~s([fermix_core.providers."or.chard"] primary (recorded by the newer Fermix, ) <>
                 "and not found in the file as this one reads it)"
    end

    test "a key this build knows is unaffected, and a file of its own generation reads whole" do
      document = recorded_voice([%{voice_entry("refuse") | "key" => "rate"}])
      {known, left} = SettingsGeneration.known(document, 2, voice_registry())
      assert left == [{:key, @voice, "lantern"}]
      assert known["fermix_core"]["voice"] == %{"enabled" => true, "rate" => 3}

      own = recorded_voice([voice_entry("refuse")], 2)
      assert SettingsGeneration.known(own, 2, voice_registry()) == {own, []}
    end

    # Only an entry's own fields are checked: one a later generation adds
    # is ignored, so the entry reads as before.
    test "a record this build cannot read stops it by name, and a field it does not know is ignored" do
      entry = voice_entry("refuse")

      for record <- [
            "[fermix_core.voice] lantern refuse",
            ["[fermix_core.voice] lantern refuse"],
            [Map.delete(entry, "path")],
            [Map.delete(entry, "key")],
            [Map.delete(entry, "action")],
            [%{entry | "path" => "fermix_core.voice"}],
            [%{entry | "path" => []}],
            [%{entry | "path" => ["fermix_core", 3]}],
            [%{entry | "key" => true}],
            [%{entry | "action" => ["refuse"]}],
            [voice_entry("off")],
            [voice_entry("off", %{"switch" => 1})]
          ] do
        assert_raise ArgumentError, ~r/\[fermix_core.settings\] requires/, fn ->
          SettingsGeneration.known(recorded_voice(record), 2, voice_registry())
        end
      end

      added = voice_entry("off", %{"switch" => "enabled", "since" => 4})
      {_known, left} = SettingsGeneration.known(recorded_voice([added]), 2, voice_registry())
      assert left == [{:off, @voice, "lantern", "enabled"}]
    end

    test "a save records each declared key the file holds, and only those" do
      registry =
        Map.put(@registry, ["fermix_core", "providers", "*"], ["default_model", "primary"])

      rendered = """
      [fermix_core.providers.orchard]
      primary = true

      [fermix_core.providers.lark]
      primary = false

      [fermix_core.providers.heron]
      default_model = "heron-1"
      """

      stale =
        ~s([fermix_core.settings]\nrequires = [{path = ["fermix_core", "providers", "lark"], ) <>
          ~s(key = "primary", action = "refuse"}]\n)

      orchard =
        {:ok,
         ~s([{path = ["fermix_core", "providers", "orchard"], key = "primary", ) <>
           ~s(action = "refuse"}])}

      carry =
        &SettingsGeneration.carried(&1, stale, %{}, fn -> &1 end, 2, registry, %{}, @requires)

      assert record_of(carry.(rendered)) == orchard

      none = String.replace(rendered, "primary = true", "primary = false")
      assert record_of(carry.(none)) == :absent

      assert none
             |> SettingsGeneration.stamped(%{}, 2, registry, @requires)
             |> record_of() == :absent

      assert rendered
             |> SettingsGeneration.stamped(%{}, 2, registry, @requires)
             |> record_of() == orchard
    end

    # The key comes back with the record and the switch; a switch chosen on
    # this build keeps the key and drops its record, so the section runs as
    # chosen on the next start.
    test "a save of a newer file puts the key back with its record, unless the switch was chosen" do
      record =
        ~s([{path = ["fermix_core", "voice"], key = "lantern", action = "off", ) <>
          ~s(switch = "enabled", since = 4}])

      previous = """
      [fermix_core.settings]
      generation = 3
      requires = #{record}

      [fermix_core.voice]
      enabled = true
      rate = 3
      lantern = "wide"
      """

      old = ConfigStore.decode(previous)
      unchanged = "[fermix_core.voice]\nenabled = false\nrate = 3\n"

      carry =
        &SettingsGeneration.carried(&1, previous, old, fn -> unchanged end, 2, voice_registry())

      carried = carry.(unchanged)
      assert ConfigText.value(carried, "fermix_core.voice", "lantern") == {:ok, ~s("wide")}
      assert ConfigText.value(carried, "fermix_core.voice", "enabled") == {:ok, "true"}
      assert record_of(carried) == {:ok, record}

      carried = carry.(String.replace(unchanged, "false", "true"))
      assert ConfigText.value(carried, "fermix_core.voice", "lantern") == {:ok, ~s("wide")}
      assert ConfigText.value(carried, "fermix_core.voice", "enabled") == {:ok, "true"}
      assert record_of(carried) == :absent
    end
  end

  describe "stamped/5" do
    test "writes the larger of the build's generation and the file's, every other line kept" do
      text = "# kept\n[fermix_core.agent]\nname = \"Rowan\"\n"
      stamped = &SettingsGeneration.stamped(text, &1, 2, @registry, %{})
      assert String.starts_with?(stamped.(%{}), text)

      assert stamped.(stamped_document(5)) |> stamp_of() == "5"
      assert stamped.(stamped_document(1)) |> stamp_of() == "2"
      assert stamped.(%{}) |> stamp_of() == "2"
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
          do: assert(registry[["fermix_core", "settings"]] == ["generation", "requires"])
    end
  end

  # Each section's own module says its keys (`config_keys/0`), and the
  # registry lists those modules by hand: one left out has its table missing
  # from both files, so this build would withhold its own section from a
  # newer file, and the generation gate would not move. Held by what the
  # registry's compiled code calls, since a key list as small as `enabled`
  # sits inside many other tables.
  test "the registry reads every section module's own key list" do
    called = remote_calls(SettingsRegistry)

    for app <- [:fermix_core, :fermix_channels],
        {:ok, modules} = :application.get_key(app, :modules),
        :ok = :code.ensure_modules_loaded(modules),
        module <- modules,
        function_exported?(module, :config_keys, 0) do
      assert {module, :config_keys} in called or {module, :accepted_keys} in called,
             "FermixCore.Setup.SettingsRegistry never reads #{inspect(module)}.config_keys/0: " <>
               "add its table to the registry's modules/0"
    end
  end

  # A guard on keys neither file holds would never reach the registry, and
  # its value would stop the boot as if it had none.
  test "every guard checks keys one of the settings files holds" do
    held =
      for file <- SettingsRegistry.files(),
          {path, guards} <- SettingsRegistry.guards(file),
          guard <- guards,
          do: {Enum.join(path, "."), guard_keys(guard)}

    for {table, guards} <- ConfigStore.settings_guards(), guard <- guards do
      declared = {table, guard_keys(guard)}
      assert declared in held, "#{inspect(declared)} is in neither file's registry"
    end
  end

  # A declaration on a key neither file holds would never be recorded.
  test "every declared requirement names a key, and switch, one of the settings files holds" do
    held =
      for file <- SettingsRegistry.files(),
          {path, keys} <- SettingsRegistry.requires(file),
          key <- Map.keys(keys),
          do: {Enum.join(path, "."), key}

    for {table, keys} <- ConfigStore.settings_requires(), key <- Map.keys(keys) do
      assert {table, key} in held, "#{table} #{key} is in neither file's registry"
    end
  end

  # Every remote call `module`'s compiled code makes, as `{module, function}`.
  defp remote_calls(module) do
    {:ok, {^module, [debug_info: {:debug_info_v1, backend, data}]}} =
      :beam_lib.chunks(:code.which(module), [:debug_info])

    {:ok, forms} = backend.debug_info(:erlang_v1, module, data, [])
    collect_calls(forms, MapSet.new())
  end

  defp collect_calls({:remote, _line, {:atom, _, module}, {:atom, _, function}}, acc),
    do: MapSet.put(acc, {module, function})

  defp collect_calls(form, acc) when is_tuple(form),
    do: collect_calls(Tuple.to_list(form), acc)

  defp collect_calls(forms, acc) when is_list(forms),
    do: Enum.reduce(forms, acc, &collect_calls/2)

  defp collect_calls(_leaf, acc), do: acc

  # What a guard withholds, the keys it checks and the switches it turns
  # off, as strings in order.
  defp guard_keys({withholds, domains}), do: guard_keys({withholds, domains, %{}})

  defp guard_keys({withholds, domains, action}) do
    names = &(&1 |> Enum.map(fn key -> to_string(key) end) |> Enum.sort())
    switches = if action == :refuse, do: [], else: Map.keys(action)

    {if(withholds == :table, do: :table, else: names.(withholds)), names.(Map.keys(domains)),
     names.(switches)}
  end

  # The gate that keeps the generation honest: a key or table added to or
  # removed from a section's own list changes the registry, and an older
  # build would then refuse a file this one writes, or read a newer file's
  # key as its own, unless the generation moves with it. Each key added is
  # named with what an older build does when a file holds it.
  test "the registry is the one this generation was released with" do
    registry =
      Jason.OrderedObject.new(
        for file <- SettingsRegistry.files(),
            do: {file, registry_json(SettingsRegistry.tables(file))}
      )

    guards =
      Jason.OrderedObject.new(
        for file <- SettingsRegistry.files(),
            do: {file, guards_json(SettingsRegistry.guards(file))}
      )

    requires =
      Jason.OrderedObject.new(
        for file <- SettingsRegistry.files(),
            do: {file, requires_json(SettingsRegistry.requires(file))}
      )

    snapshot = @snapshot |> File.read!() |> Jason.decode!()
    copy = [{"files", registry}, {"guards", guards}, {"requires", requires}]

    assert snapshot ==
             Map.new([{"generation", SettingsGeneration.generation()} | copy], fn {key, value} ->
               {key, Jason.decode!(Jason.encode!(value))}
             end),
           """
           The settings registry changed without the settings generation.
           #{added_keys(snapshot)}
           Raise @generation in FermixCore.Setup.SettingsGeneration by one, then write
           #{Path.relative_to_cwd(@snapshot)} again with:

           #{Jason.encode!(Jason.OrderedObject.new([{"generation", SettingsGeneration.generation() + 1} | copy]), pretty: true)}
           """
  end

  # A released generation is frozen: its release pull request recorded its
  # copy (`scripts/release/settings_released.py --record`), and a number
  # that shipped never takes another registry, so a change takes the next
  # number, and two lines that used one number fail here when they meet,
  # never in a home.
  test "the copy is the one its generation was released with, and no released one is above it" do
    copy = @snapshot |> File.read!() |> Jason.decode!()
    released = @released |> File.read!() |> Jason.decode!()
    generation = copy["generation"]
    above = for {number, _copy} <- released, String.to_integer(number) > generation, do: number

    assert above == [],
           "settings generation #{Enum.join(above, ", ")} was released, above this tree's " <>
             "#{generation}: raise @generation in FermixCore.Setup.SettingsGeneration above it, " <>
             "then write #{Path.relative_to_cwd(@snapshot)} again"

    assert Map.get(released, to_string(generation), copy) == copy,
           "settings generation #{generation} was released with another registry, so it " <>
             "cannot change: raise @generation in FermixCore.Setup.SettingsGeneration by one, " <>
             "then write #{Path.relative_to_cwd(@snapshot)} again"
  end

  # Each key the registry holds that `snapshot` does not, with what an older
  # build that does not know it does when a file holds it.
  defp added_keys(snapshot) do
    added =
      for file <- SettingsRegistry.files(),
          requires = SettingsRegistry.requires(file),
          {path, keys} <- Enum.sort(SettingsRegistry.tables(file)),
          is_list(keys),
          copied = get_in(snapshot, ["files", file, Enum.join(path, ".")]),
          key <- keys -- if(is_list(copied), do: copied, else: []),
          do:
            "  #{file} [#{Enum.join(path, ".")}] #{key}: #{declared_action(requires, path, key)}"

    if added == [],
      do: "",
      else:
        "Each key added runs without on an older Fermix unless ConfigStore.settings_requires/0 " <>
          "declares otherwise:\n" <> Enum.join(added, "\n") <> "\n"
  end

  defp declared_action(requires, path, key) do
    found =
      Enum.find_value(requires, fn {pattern, keys} ->
        same =
          length(pattern) == length(path) and
            Enum.all?(Enum.zip(pattern, path), fn {a, b} -> a in [b, "*"] end)

        if same, do: Map.get(keys, key)
      end)

    case found do
      nil -> "runs without it"
      {:refuse, _values} -> "refuses to boot"
      {{:off, switch}, _values} -> "runs its section off by #{switch}"
    end
  end

  defp requires_json(requires) do
    requires
    |> Enum.map(fn {path, keys} ->
      {Enum.join(path, "."),
       keys
       |> Enum.map(fn {key, requirement} -> {key, requirement_json(requirement)} end)
       |> Enum.sort()
       |> Jason.OrderedObject.new()}
    end)
    |> Enum.sort()
    |> Jason.OrderedObject.new()
  end

  defp requirement_json({:refuse, values}),
    do: Jason.OrderedObject.new([{"action", "refuse"}, {"when", values_json(values)}])

  defp requirement_json({{:off, switch}, values}),
    do:
      Jason.OrderedObject.new([
        {"action", "off"},
        {"switch", switch},
        {"when", values_json(values)}
      ])

  defp values_json(:any), do: "any"
  defp values_json(values), do: values

  defp registry_json(tables) do
    tables
    |> Enum.map(fn {path, keys} -> {Enum.join(path, "."), keys_json(keys)} end)
    |> Enum.sort()
    |> Jason.OrderedObject.new()
  end

  defp guards_json(guards) do
    guards
    |> Enum.map(fn {path, table_guards} ->
      {Enum.join(path, "."), Enum.map(table_guards, &guard_json/1)}
    end)
    |> Enum.sort()
    |> Jason.OrderedObject.new()
  end

  # The switches a guard turns off are this build's own way to run without
  # a value: no older build reads them, so they raise nothing.
  defp guard_json({withholds, domains, _off}), do: guard_json({withholds, domains})
  defp guard_json({:table, domains}), do: guard_json({"table", domains})

  defp guard_json({withholds, domains}) do
    accepts =
      domains
      |> Enum.map(fn {key, domain} -> {key, domain_json(domain)} end)
      |> Enum.sort()
      |> Jason.OrderedObject.new()

    Jason.OrderedObject.new([{"withholds", withholds}, {"accepts", accepts}])
  end

  defp domain_json({kind, accepted}) when kind in [:exact, :folded],
    do: %{Atom.to_string(kind) => accepted}

  defp domain_json(:any), do: "any"
  defp domain_json({:each, domain}), do: %{"each" => domain_json(domain)}

  defp domain_json({:by, key, default, domains}) do
    picked =
      domains
      |> Enum.map(fn {value, domain} -> {value, domain_json(domain)} end)
      |> Enum.sort()
      |> Jason.OrderedObject.new()

    Jason.OrderedObject.new([{"by", key}, {"default", default}, {"domains", picked}])
  end

  # Only a withheld value reads what the render would be for the file unchanged.
  defp unread_baseline, do: flunk("the baseline was read with no value withheld")

  # `[fermix_core.agent]` saved over a newer file whose provider this build
  # refuses, `unchanged` what the render is for that file unchanged.
  defp carried_agent(rendered, unchanged) do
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

    SettingsGeneration.carried(
      rendered,
      previous,
      old,
      fn -> unchanged end,
      2,
      @registry,
      @guards
    )
  end

  defp keys_json(:any), do: "any"
  defp keys_json(keys), do: keys

  # `[fermix_core.voice]` in a file stamped `generation`, its record `record`.
  defp recorded_voice(record, generation \\ 3) do
    %{
      "fermix_core" => %{
        "settings" => %{"generation" => generation, "requires" => record},
        "voice" => %{"enabled" => true, "rate" => 3, "lantern" => "wide"}
      }
    }
  end

  defp voice_registry, do: Map.put(@registry, @voice, ["enabled", "rate"])

  defp voice_entry(action, fields \\ %{}),
    do: Map.merge(%{"path" => @voice, "key" => "lantern", "action" => action}, fields)

  defp record_of(text), do: ConfigText.value(text, "fermix_core.settings", "requires")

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
