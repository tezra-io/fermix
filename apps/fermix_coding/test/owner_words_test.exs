defmodule FermixCoding.OwnerWordsTest do
  use ExUnit.Case, async: true
  alias FermixCoding.Claude
  alias FermixCoding.Claude.OwnerWords
  alias FermixCoding.Codex

  test "a command reads as the owner typed it, whatever the order of its parts" do
    for {recorded, typed} <- [
          {"<command-name>/orchard</command-name>\n   <command-message>orchard</command-message>\n" <>
             "   <command-args></command-args>", "/orchard"},
          {"<command-message>orchard</command-message>\n<command-name>/orchard</command-name>",
           "/orchard"},
          {"<command-args>\n  count the crates \n</command-args><command-name>/orchard</command-name>",
           "/orchard count the crates"},
          {"<command-name>/orchard</command-name><command-args>  </command-args>\n", "/orchard"},
          {"<bash-input>ls crates</bash-input>", "! ls crates"},
          {"<bash-input>ls</bash-input><bash-stdout>twelve</bash-stdout><bash-stderr></bash-stderr>",
           "! ls"}
        ],
        do: assert(OwnerWords.read(recorded) == {:command, typed})
  end

  test "what a command printed, and a message that is only its surroundings, hold no words" do
    for recorded <- [
          "<local-command-stdout>Twelve crates</local-command-stdout>",
          "<local-command-stderr>No crates</local-command-stderr>",
          "<local-command-caveat>Written by a command</local-command-caveat>",
          "<bash-stdout>twelve</bash-stdout><bash-stderr></bash-stderr>",
          "<command-message>orchard</command-message>",
          "<system-reminder>A note</system-reminder>\n",
          "<ide_opened_file>notes.txt is open</ide_opened_file>",
          "<ide_selection>a line</ide_selection> <system-reminder>A note</system-reminder>"
        ],
        do: assert(OwnerWords.read(recorded) == :none, recorded)
  end

  test "words after a reminder or an editor's block are the owner's, and all of them" do
    for {recorded, words} <- [
          {"<system-reminder>\nA note\n</system-reminder>\nCount them", "Count them"},
          {"<ide_selection>a line</ide_selection>\n<ide_opened_file>b</ide_opened_file>\n\nFix\nit",
           "Fix\nit"},
          {"<system-reminder>A</system-reminder><command-name>/orchard</command-name>",
           "/orchard"}
        ],
        do: assert({_kind, ^words} = OwnerWords.read(recorded))
  end

  # The owner writes about markup too, and nothing they typed is ever dropped.
  test "any other text in angle brackets is the owner's, as it stands" do
    for text <- [
          "<b>bold</b> shows as text",
          "<command-name> is not closed",
          "<command-name>/orchard</command-name> is what it writes",
          "<bash-stdout>a</bash-stdout> and then <bash-stdout>b</bash-stdout> again",
          "<crate-list>twelve</crate-list> renders empty",
          "<crate-list>twelve</crate-list>",
          "Why <system-reminder>this</system-reminder>?",
          "  Leading space stays\n"
        ],
        do: assert(OwnerWords.read(text) == {:words, text})
  end

  test "what a command printed stays hidden however much it is" do
    printed = String.duplicate("A crate of apples. ", 900_000)
    assert OwnerWords.read("<local-command-stdout>#{printed}</local-command-stdout>") == :none

    assert OwnerWords.read("<system-reminder>#{printed}</system-reminder>\nCount them") ==
             {:words, "Count them"}
  end

  test "a transcript's rows show the owner's words, on every app" do
    row = &%{"type" => "user", "uuid" => "u-1", "message" => %{"content" => &1}}
    block = &%{"type" => "text", "text" => &1}
    command = "<command-name>/orchard</command-name><command-args>north</command-args>"

    for client <- [:phone, :desktop] do
      assert [%{kind: "user", text: "/orchard north", item_id: _}] =
               Claude.items(row.(command), client)

      assert [%{kind: "user", text: "Count them"}] =
               Claude.items(
                 row.([block.("<ide_selection>a</ide_selection>"), block.("Count them")]),
                 client
               )

      for hidden <- [
            "<local-command-stdout>Twelve</local-command-stdout>",
            [block.("<ide_opened_file>notes.txt</ide_opened_file>")]
          ],
          do: assert(Claude.items(row.(hidden), client) == [])
    end

    # Codex records the owner's message as it was sent.
    sent = %{"type" => "userMessage", "id" => "u1", "content" => [block.(command)]}
    assert [%{text: ^command}] = Codex.items(sent, :desktop)
  end

  # Claude Code writes the command as the owner typed it, and what the skill told the agent
  # behind it as a row of its own.
  test "a turn that ran a command or a skill shows its words, and none of what it told the agent" do
    row = &%{"type" => "user", "uuid" => &1, "message" => %{"content" => &2}}
    block = &%{"type" => "text", "text" => &1}

    command =
      "<command-message>shelf:orchard</command-message>\n" <>
        "<command-name>/shelf:orchard</command-name>\n<command-args>north</command-args>"

    told = Map.put(row.("u-2", [block.("Count every crate of the orchard.")]), "isMeta", true)

    for client <- [:phone, :desktop] do
      assert [%{kind: "user", text: "/shelf:orchard north"}] =
               Claude.items(row.("u-1", command), client)

      assert Claude.items(told, client) == []
    end

    # Codex has the skill beside the text, which is as the owner wrote it.
    skill = %{"type" => "skill", "name" => "orchard", "path" => "/shelf/orchard/SKILL.md"}
    content = [block.("$orchard north"), skill]
    sent = %{"type" => "userMessage", "id" => "u1", "content" => content}

    for client <- [:phone, :desktop] do
      assert [%{kind: "user", text: "$orchard north"} = shown] = Codex.items(sent, client)
      refute inspect(shown) =~ "/shelf"
    end
  end
end
