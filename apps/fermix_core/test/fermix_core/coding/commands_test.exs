defmodule FermixCore.Coding.CommandsTest do
  # The commands and skills a harness's program lists: what is kept of them, what an app is
  # shown, and what a message that was written with one takes with it to the program.
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Commands
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol
  alias FermixTestSupport.SafeRm

  @file_path "/shelf/orchard/SKILL.md"

  defp said(name, more \\ %{}) do
    Map.merge(%{name: name, description: "Count the crates", kind: "command", sign: "/"}, more)
  end

  defp kept(rows, agent \\ "claude"), do: Commands.kept(agent, rows)
  defp names(entries), do: Enum.map(entries, & &1.name)

  test "each entry has what starts the message that runs it, and only what its program said" do
    more = %{hint: "[row]", source: "user", kind: "skill"}
    assert [plain, skill] = kept([said("count"), said("shelf:orchard", more)])

    assert Map.delete(plain, :id) ==
             %{name: "count", description: "Count the crates", kind: "command", insert: "/count "}

    assert Map.delete(skill, :id) == %{
             name: "shelf:orchard",
             description: "Count the crates",
             hint: "[row]",
             kind: "skill",
             source: "user",
             insert: "/shelf:orchard "
           }

    # A program that says nothing of what one is for, or of what follows it, is not made to.
    for none <- [nil, "", " \n "] do
      assert [%{description: ""} = entry] =
               kept([said("count", %{description: none, hint: none})])

      refute is_map_key(entry, :hint)
    end
  end

  test "they stay in the program's order, 500 at most, each ID once" do
    assert names(kept([said("pears"), said("apples"), said("pears")])) == ~w(pears apples)
    many = for n <- 1..600, do: said("crate-#{n}")
    assert names(kept(many)) == for(n <- 1..500, do: "crate-#{n}")
  end

  test "an ID stands for as long as its entry does, and no two entries share one" do
    skill = said("orchard", %{kind: "skill", path: @file_path})

    rows = [
      said("orchard"),
      skill,
      %{skill | path: "/other/orchard/SKILL.md"},
      %{said("orchard") | kind: "skill"}
    ]

    ids = Enum.map(kept(rows), & &1.id)
    assert length(Enum.uniq(ids)) == 4
    # What is said of one can change, and a list can be read again.
    assert ids ==
             rows |> Enum.map(&%{&1 | description: "Other words"}) |> kept() |> Enum.map(& &1.id)

    assert hd(ids) != hd(kept([hd(rows)], "codex")).id
    for id <- ids, do: assert(id =~ ~r/\A[A-Za-z0-9_-]{1,128}\z/)
  end

  test "text is one line, cut at its bound and never inside a character" do
    words = %{description: "Count\n\tthe\u202E  crates", hint: "[row]\r\n[shelf]"}
    assert [%{description: "Count the crates", hint: "[row] [shelf]"}] = kept([said("a", words)])

    long = String.duplicate("é", 400)
    cut = %{description: "a" <> long, hint: "a" <> long, source: "a" <> long}
    assert [entry] = kept([said("a", cut)])

    for {field, most} <- [description: 240, hint: 100, source: 60] do
      assert byte_size(entry[field]) == most - 1
      assert String.valid?(entry[field])
    end
  end

  # A name that was cut, or one that reads as another, would run nothing or something else.
  test "an entry whose name could not be written in a message is left out" do
    longest = String.duplicate("a", 100)
    odd = ["", longest <> "a", "two words", "line\n", "turned\u202Ename", <<255>>, nil, 7]
    assert names(kept(Enum.map([longest | odd], &said/1))) == [longest]
    assert kept([%{said("a") | description: 7}]) |> hd() |> Map.fetch!(:description) == ""
  end

  test "an app is shown the list without a path of this computer" do
    listed = kept([said("orchard", %{kind: "skill", sign: "$", path: @file_path})], "codex")
    assert {:ok, [shown]} = Commands.shown(%{commands: listed})
    assert shown == Map.delete(hd(listed), :path)
    assert Enum.sort(Map.keys(shown)) == ~w(description id insert kind name)a
    assert Commands.shown(%{commands: []}) == {:ok, []}
    assert Commands.shown(%{models: []}) == {:error, :unsupported_operation}
  end

  # The longest line of every transport is the same. The list goes in one answer.
  test "the largest list an app can be shown fits one answer" do
    wide = &String.duplicate(<<0x10FFFD::utf8>>, div(&1, 4))
    quoted = &String.duplicate("\"", &1)

    for fill <- [wide, quoted] do
      rows =
        for n <- 1000..1499 do
          name = "#{n}" <> String.duplicate("\"", 96)
          said(name, %{description: fill.(240), hint: fill.(100), source: fill.(60)})
        end

      {:ok, shown} = Commands.shown(%{commands: kept(rows)})
      assert length(shown) == 500

      answer = %{type: "coding_result", request_id: String.duplicate("r", 128)}
      size = byte_size(Jason.encode!(Map.put(answer, :commands, shown)))
      assert size < div(Protocol.line_bytes() * 3, 4)
    end
  end

  describe "a message written with an entry" do
    setup do
      dir = SafeRm.make_tmp_dir!("code-skill")
      on_exit(fn -> SafeRm.rm_rf!(dir) end)
      path = Path.join(dir, "SKILL.md")
      File.write!(path, "Count the crates")
      skill = said("orchard", %{kind: "skill", sign: "$", path: path})
      facts = %{commands: kept([skill, %{skill | name: "orchard-map"}], "codex")}
      %{facts: facts, path: path, dir: dir}
    end

    defp chosen(facts, agent, entry, text), do: Commands.chosen(facts, agent, entry.id, text)

    test "goes to Claude Code as its words alone" do
      [entry] = kept([said("count")])
      facts = %{commands: [entry]}

      for text <- ["/count north", "north"],
          do: assert(chosen(facts, "claude", entry, text) == {:ok, %{}})
    end

    # Its program said the two, and no more of either than its name and a line.
    test "goes to Antigravity as its words alone" do
      said = [%{"name" => "prune", "description" => "Cut back"}]

      assert [%{insert: "/prune ", kind: "command"} = entry] =
               kept(Harnesses.fetch!("antigravity").commands_said(said), "antigravity")

      assert Map.keys(entry) -- ~w(id name description kind insert)a == []
      assert chosen(%{commands: [entry]}, "antigravity", entry, "/prune the roses") == {:ok, %{}}
    end

    test "has the skill beside it for Codex, while the words still name it", ctx do
      %{facts: facts, path: path} = ctx
      [skill, map] = facts.commands
      beside = {:ok, %{skill: %{name: "orchard", path: path}}}

      for text <- [
            "$orchard",
            "$orchard ",
            "$orchard north",
            "Use $orchard, then stop",
            "($orchard: now)"
          ],
          do: assert(chosen(facts, "codex", skill, text) == beside)

      for text <- [
            "orchard",
            "$orchard-map",
            "$orchards",
            "$orchard:north",
            "a$orchard",
            "$$orchard",
            ""
          ],
          do: assert(chosen(facts, "codex", skill, text) == {:ok, %{}})

      assert {:ok, %{skill: %{name: "orchard-map"}}} = chosen(facts, "codex", map, "$orchard-map")
    end

    test "is refused once the entry is on the list no more", %{facts: facts} do
      [skill | _] = facts.commands
      gone = {:error, :command_unavailable}
      assert chosen(%{commands: []}, "codex", skill, "$orchard") == gone
      assert chosen(%{models: []}, "codex", skill, "$orchard") == gone
      assert Commands.chosen(facts, "codex", "orchard", "$orchard") == gone
      # One of these lists nothing at all.
      assert chosen(facts, "paper", skill, "$orchard") == gone
      assert Protocol.error("r", :command_unavailable).message =~ "Choose it again."
    end

    # Codex says nothing of a skill whose file it cannot read, and runs the words alone.
    test "is refused once the skill's file is gone, whatever the words name", ctx do
      %{facts: facts, path: path, dir: dir} = ctx
      [skill | _] = facts.commands
      gone = {:error, :command_unavailable}
      real = Path.join(dir, "kept.md")

      File.rename!(path, real)
      for text <- ["$orchard", "north"], do: assert(chosen(facts, "codex", skill, text) == gone)

      # Codex follows a link to its file.
      File.ln_s!(real, path)
      assert {:ok, %{skill: %{path: ^path}}} = chosen(facts, "codex", skill, "$orchard")
      SafeRm.rm!(real)
      assert chosen(facts, "codex", skill, "$orchard") == gone

      # A folder in its place is no file.
      SafeRm.rm!(path)
      File.mkdir!(path)
      assert chosen(facts, "codex", skill, "$orchard") == gone
    end
  end
end
