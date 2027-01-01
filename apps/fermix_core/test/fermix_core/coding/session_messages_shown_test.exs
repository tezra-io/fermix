defmodule FermixCore.Coding.SessionMessagesShownTest do
  @moduledoc """
  A message another session sent shows as that session's in every reader of a
  native history, with who sent it and only its words: never as the owner's,
  and never with what Fermix or Claude Code wrote around it for the agent.
  """
  use ExUnit.Case, async: true
  alias FermixCoding.Claude
  alias FermixCoding.Codex
  alias FermixCoding.Items
  alias FermixCoding.SessionMessage
  alias FermixCore.Coding.Executor.ClaudeTranscript
  alias FermixCore.Coding.Executor.History
  alias FermixCore.Coding.Executor.NativeEvidence
  alias FermixCore.Coding.Store.Segments
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.WireSchema

  @schema Path.expand("../../../priv/companion/coding.schema.json", __DIR__)
          |> File.read!()
          |> Jason.decode!()

  @id "70000000-0000-4000-8000-0000000000c1"
  @sender %{
    task_id: "t_9",
    title: "Harbour app",
    agent: "codex",
    kind: "message",
    project: "harbour",
    reply: true
  }
  @from Map.delete(@sender, :reply)
  @words "The contract changed.\nUse `sent_at` now."
  @helper "a0123456789abcdef"
  @peer %{title: "Orchard", agent: "claude", kind: "message"}

  setup do
    root = SafeRm.make_tmp_dir!("code-session-messages")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    file = Path.join([root, "projects/project", @id <> ".jsonl"])
    File.mkdir_p!(Path.dirname(file))
    task = %{task_id: "t", native_id: @id, agent: "claude", source_path: file, cwd: root}
    key = %{key: :crypto.strong_rand_bytes(32), aad: "one-owner"}
    %{root: root, task: task, opts: [claude_config_dir: root, reference: key]}
  end

  defp wrapped(sender \\ @sender), do: SessionMessage.wrap(sender, @words)

  defp row(uuid, type, fields),
    do:
      Map.merge(
        %{"sessionId" => @id, "uuid" => uuid, "type" => type, "isSidechain" => false},
        fields
      )

  defp asked(uuid, content),
    do: row(uuid, "user", %{"message" => %{"role" => "user", "content" => content}})

  defp said(uuid, text) do
    content = [%{"type" => "text", "text" => text}]
    message = %{"model" => "claude-x", "stop_reason" => "end_turn", "content" => content}
    row(uuid, "assistant", %{"message" => message})
  end

  # Another Claude Code session's message, as Claude Code writes one that
  # started a turn.
  defp peer(uuid, origin \\ %{}) do
    text = ~s(<cross-session-message from="invented" from-name="Orchard">\nPears?\n</x>)
    origin = Map.merge(%{"kind" => "peer", "name" => "Orchard", "body" => "Pears?"}, origin)

    uuid
    |> asked(text)
    |> Map.merge(%{"isMeta" => true, "origin" => origin})
  end

  # A message the agent read while it worked, as Claude Code keeps it.
  defp queued(uuid, prompt, fields) do
    attachment = %{"type" => "queued_command", "commandMode" => "prompt", "prompt" => prompt}
    row(uuid, "attachment", %{"attachment" => Map.merge(attachment, fields)})
  end

  defp human(uuid, prompt), do: queued(uuid, prompt, %{"origin" => %{"kind" => "human"}})

  defp save(ctx, rows) do
    lines = for row <- rows, do: Jason.encode!(Map.put(row, "cwd", ctx.root)) <> "\n"
    File.write!(ctx.task.source_path, lines)
  end

  test "a wrapped prompt is its sender's words with who sent it, for both agents and clients" do
    shown = %{kind: "user", text: @words, from: @from}

    for text <- [wrapped(), "<system-reminder>Invented</system-reminder>\n" <> wrapped()],
        content <- [text, [%{"type" => "text", "text" => text}]],
        client <- [:desktop, :phone] do
      assert [item] = Claude.items(asked("u1", content), client)
      assert Map.delete(item, :item_id) == shown
    end

    codex = %{
      "type" => "userMessage",
      "id" => "m1",
      "content" => [%{"type" => "text", "text" => wrapped(), "text_elements" => []}]
    }

    for client <- [:desktop, :phone],
        do: assert(Codex.items(codex, client) == [Map.put(shown, :item_id, "m1")])

    assert Items.message(wrapped(), []) == shown
    assert Items.message("Use `sent_at` now.", []) == %{kind: "user", text: "Use `sent_at` now."}
  end

  test "an answer and a notice name themselves, and a sender may have no project" do
    for kind <- ["answer", "notice"] do
      sender = @sender |> Map.delete(:project) |> Map.put(:kind, kind)
      from = Map.take(sender, [:task_id, :title, :agent, :kind])
      assert %{from: ^from, text: @words} = Items.message(wrapped(sender), [])
    end
  end

  test "a message with no words still says who sent it, and a long one says it was cut" do
    empty = SessionMessage.wrap(@sender, "")
    assert Items.message(empty, []) == %{kind: "user", text: "", from: @from}
    assert [%{text: "", from: @from}] = Claude.items(asked("u1", empty), :phone)

    long = SessionMessage.wrap(@sender, String.duplicate("p", 300_000))
    assert %{truncated: true, from: @from, text: "p" <> _ = text} = Items.message(long, [])
    refute text =~ "fermix"
  end

  test "a message Claude Code carried itself shows as the other session's, by its name" do
    for client <- [:desktop, :phone] do
      assert [item] = Claude.items(peer("p1"), client)
      assert Map.delete(item, :item_id) == %{kind: "user", text: "Pears?", from: @peer}

      absorbed = queued("p2", "wrapped", %{"isMeta" => true, "origin" => peer("p2")["origin"]})
      assert [read] = Claude.items(absorbed, client)
      assert Map.delete(read, :item_id) == %{kind: "user", text: "Pears?", from: @peer}
    end

    # Claude Code's stream names a message by itself, so what the agent read
    # while it worked is not named by the row that says so.
    read = %{"origin" => peer("p2")["origin"], "source_uuid" => "p1"}
    assert [%{item_id: id}] = Claude.items(queued("p3", "wrapped", read), :desktop)
    assert [%{item_id: ^id}] = Claude.items(peer("p1"), :desktop)
    refute match?([%{item_id: ^id}], Claude.items(peer("p3"), :desktop))

    for name <- [nil, "", " \n", 7] do
      assert [%{from: from}] = Claude.items(peer("p1", %{"name" => name}), :desktop)
      assert from == %{@peer | title: "Claude Code"}
    end

    broad = String.duplicate("n", 400)
    assert [%{from: from}] = Claude.items(peer("p1", %{"name" => "Pear\n " <> broad}), :desktop)
    assert from.title == String.slice("Pear " <> broad, 0, 200)
  end

  test "a message of Claude Code's own with nothing to read shows nothing and opens nothing" do
    for origin <- [%{"body" => nil}, %{"body" => ""}, %{"kind" => "invented"}] do
      assert Claude.items(peer("p1", origin), :desktop) == []
      refute ClaudeTranscript.prompt?(peer("p1", origin))
    end

    aside = Map.put(peer("p1"), "isSidechain", true)
    assert Claude.items(aside, :desktop) == []
    refute ClaudeTranscript.prompt?(aside)
  end

  test "what the agent read while it worked shows in that turn, but for what nobody said" do
    assert [%{kind: "user", text: "And the tests"} = steer] =
             Claude.items(human("q1", "And the tests"), :desktop)

    refute Map.has_key?(steer, :from)
    blocks = [%{"type" => "text", "text" => wrapped()}]
    assert [%{text: @words, from: @from}] = Claude.items(human("q1", blocks), :phone)
    assert [%{text: "Typed"}] = Claude.items(queued("q1", "Typed", %{}), :phone)

    for fields <- [
          %{"isMeta" => true},
          %{"commandMode" => "bash"},
          %{"origin" => %{"kind" => "invented"}},
          %{"origin" => %{"kind" => "task-notification"}}
        ] do
      assert Claude.items(queued("q1", "Not said", fields), :desktop) == []
    end

    assert Claude.items(Map.put(human("q1", "Aside"), "isSidechain", true), :desktop) == []
  end

  # The report a helper hands back when it is done, which Claude Code keeps beside the words
  # it wraps it in for the agent. It names the helper by its type.
  defp handed(uuid, origin \\ %{}) do
    wrapped = "[Subagent hand-back] The text below is the report.\nTwelve pears."
    back = %{"handback" => true, "handbackReportText" => "Twelve pears."}
    helper = %{"name" => "general-purpose", "senderTaskId" => @helper, "body" => wrapped}
    peer(uuid, back |> Map.merge(helper) |> Map.merge(origin))
  end

  test "a helper's report is its own words, and history names the helper by its task", ctx do
    report = %{title: "general-purpose", agent: "claude", kind: "report"}

    for client <- [:desktop, :phone] do
      assert [item] = Claude.items(handed("p1"), client)
      assert Map.delete(item, :item_id) == %{kind: "user", text: "Twelve pears.", from: report}
      # What an older Claude Code kept no words of stays the message it was.
      assert [%{text: "[Subagent hand-back]" <> _, from: %{kind: "message"}}] =
               Claude.items(handed("p1", %{"handbackReportText" => nil}), client)
    end

    absorbed = %{"isMeta" => true, "origin" => handed("p2")["origin"]}
    save(ctx, [asked("u1", "Count"), queued("p2", "wrapped", absorbed), handed("p1")])

    titles = fn client ->
      assert {:ok, %{items: [_asked | reports]}} =
               History.page(ctx.task, client, %{}, ctx.opts)

      assert Enum.all?(reports, &(&1.text == "Twelve pears." and &1.from.kind == "report"))

      for item <- reports do
        sent = item |> Jason.encode!() |> Jason.decode!()
        assert WireSchema.errors(sent, WireSchema.ref("coding_item"), @schema) == []
      end

      Enum.map(reports, & &1.from.title)
    end

    assert titles.(:desktop) == ["general-purpose", "general-purpose"]
    folder = Path.join([Path.dirname(ctx.task.source_path), @id, "subagents"])
    File.mkdir_p!(folder)
    about = Path.join(folder, "agent-#{@helper}.meta.json")

    for {meta, title} <- [
          {%{"description" => " Count the pears ", "toolUseId" => "use-1"}, "Count the pears"},
          {%{"description" => "  "}, "general-purpose"},
          {%{"toolUseId" => "use-1"}, "general-purpose"},
          {["Count the pears"], "general-purpose"}
        ] do
      File.write!(about, Jason.encode!(meta))
      for client <- [:desktop, :phone], do: assert(titles.(client) == [title, title])
    end

    # The ID comes from the transcript, and is no way to another file.
    File.write!(about, Jason.encode!(%{"description" => "Count the pears"}))
    File.mkdir_p!(Path.join(folder, "agent-x"))
    save(ctx, [asked("u1", "Count"), handed("p1", %{"senderTaskId" => "x/../agent-#{@helper}"})])
    assert titles.(:desktop) == ["general-purpose"]
  end

  test "another Codex session's message shows as that session's, never as nothing" do
    sent = fn input ->
      source = "  <source_thread_id>019a2b3c-0000-7000-8000-000000000001</source_thread_id>\n"
      text = "<codex_delegation>\n#{source}  <input>#{input}</input>\n</codex_delegation>"
      output = %{"namespace" => "codex_tui", "name" => "send_message_to_thread"}
      Map.merge(output, %{"type" => "functionCallOutput", "id" => "m2", "output" => text})
    end

    from = %{title: "Codex", agent: "codex", kind: "message"}

    for client <- [:desktop, :phone] do
      assert Codex.items(sent.("Are &lt;b&gt; &amp;amp; c\nready?"), client) ==
               [%{kind: "user", item_id: "m2", text: "Are <b> &amp; c\nready?", from: from}]
    end

    # Any other output of a tool is no message.
    for other <- [
          Map.put(sent.("Ready?"), "name", "read_thread"),
          Map.put(sent.("Ready?"), "output", "Sent."),
          Map.put(sent.("Ready?"), "output", [%{"type" => "input_text", "text" => "Ready?"}]),
          sent.("")
        ],
        do: assert(Codex.items(other, :desktop) == [])
  end

  test "history gives each message its turn: its own when it started one, else the running one",
       ctx do
    save(ctx, [
      asked("u1", wrapped()),
      said("a1", "Reading it."),
      human("q1", "And the tests"),
      queued("q2", "wrapped", %{"isMeta" => true, "origin" => peer("q2")["origin"]}),
      said("a2", "Both done."),
      peer("p1"),
      said("a3", "Twelve pears.")
    ])

    [first, second] = for id <- ["u1", "p1"], do: Segments.reference("t", id)

    wanted = [
      {"user", @words, @from, first},
      {"reply", "Reading it.", nil, first},
      {"user", "And the tests", nil, first},
      {"user", "Pears?", @peer, first},
      {"reply", "Both done.", nil, first},
      {"user", "Pears?", @peer, second},
      {"reply", "Twelve pears.", nil, second}
    ]

    for client <- [:desktop, :phone] do
      assert {:ok, %{items: items}} = History.page(ctx.task, client, %{}, ctx.opts)
      assert Enum.map(items, &{&1.kind, &1.text, &1[:from], &1.turn_ref}) == wanted

      # A tail reads the same lines on from the first, and gives the same items.
      start = {0, %{turn: nil, asked: nil, line: :line}}

      assert {:ok, ^items, {_, %{turn: ^second}}} =
               History.since(ctx.task, client, start, ctx.opts)
    end
  end

  test "the newest turn is the one the other session's message started", ctx do
    chained = fn rows ->
      Enum.scan(rows, fn row, before -> Map.put(row, "parentUuid", before["uuid"]) end)
    end

    save(
      ctx,
      chained.([asked("u1", "Go"), said("a1", "Done."), peer("p1"), said("a2", "Pears.")])
    )

    assert {:ok, %{native_turn: "p1", outcome: "completed"}} = evidence(ctx, nil)
    assert {:ok, %{native_turn: "u1", outcome: "completed"}} = evidence(ctx, "u1")

    save(ctx, chained.([asked("u1", wrapped()), human("q1", "And"), said("a1", "Done.")]))
    assert {:ok, %{native_turn: "u1", outcome: "completed"}} = evidence(ctx, nil)
  end

  defp evidence(ctx, turn), do: NativeEvidence.read(ctx.task, turn, claude_config_dir: ctx.root)

  test "a title taken from a session's first words is the sender's words, never the wrapper",
       ctx do
    for {first, title} <- [
          {asked("u1", wrapped()), "The contract changed."},
          {asked("u1", [%{"type" => "text", "text" => wrapped()}]), "The contract changed."},
          {peer("p1"), "Pears?"}
        ] do
      save(ctx, [first, said("a1", "Done.")])
      assert {:ok, header} = ClaudeTranscript.header(ctx.task.source_path)
      assert header.prompt_title == title
      assert header.native_turn == first["uuid"]
    end
  end
end
