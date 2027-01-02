defmodule FermixCore.Coding.RewindPointTest do
  @moduledoc """
  The place before one of the owner's messages (`c:FermixCore.Coding.Harness.rewind_point/3`),
  found in a Claude Code transcript and in a Codex thread.
  """
  use ExUnit.Case, async: true

  alias FermixCoding.Claude.Items
  alias FermixCoding.SessionMessage
  alias FermixCore.Coding.Executor.ClaudeRewind
  alias FermixCore.Coding.Executor.CodexRewind
  alias FermixCore.Coding.Executor.History
  alias FermixCore.Coding.Executor.Rewind
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixTestSupport.CodexReaders
  alias FermixTestSupport.PagedCodex
  alias FermixTestSupport.SafeRm

  @id "70000000-0000-4000-8000-0000000000d1"
  @gone {:error, :rewind_unavailable}

  describe "in Claude Code" do
    setup do
      root = SafeRm.make_tmp_dir!("claude-rewind")
      on_exit(fn -> SafeRm.rm_rf!(root) end)
      path = Path.join([root, "projects", "orchard", @id <> ".jsonl"])
      File.mkdir_p!(Path.dirname(path))
      orchard = Path.join(root, "orchard")
      File.mkdir_p!(orchard)
      task = %{task_id: "t", native_id: @id, agent: "claude", source_path: path, cwd: orchard}
      key = %{key: :crypto.strong_rand_bytes(32), aad: "one-owner"}
      %{path: path, task: task, opts: [claude_config_dir: root, reference: key]}
    end

    test "it is the last reply before the message, and says how many turns go", ctx do
      write(ctx, [
        said("u1", nil, "Count the trees"),
        reply("a1", "u1", "One moment"),
        reply("a2", "a1", "Nineteen"),
        said("u2", "a2", "Plant two more"),
        reply("a3", "u2", "Planted"),
        said("u3", "a3", "And water them"),
        reply("a4", "u3", "Watered")
      ])

      assert point(ctx, "u3") == {:ok, place("u3", "a3", 1)}
      assert point(ctx, "u2") == {:ok, place("u2", "a2", 2)}
      # Claude Code has no name for the place before the first.
      assert point(ctx, "u1") == {:ok, place("u1", nil, 3)}
      for reply <- ["a1", "a4"], do: assert(point(ctx, reply) == @gone)
      assert ClaudeRewind.point(ctx.task, "no-item", ctx.opts) == @gone
    end

    test "a turn nobody answered goes with the one after it", ctx do
      write(ctx, [
        said("u1", nil, "Count the trees"),
        reply("a1", "u1", "Nineteen"),
        said("u2", "a1", "Plant two more"),
        said("u3", "u2", "Or three"),
        reply("a3", "u3", "Planted")
      ])

      assert point(ctx, "u3") == {:ok, place("u3", "a1", 2)}
    end

    test "only a copy goes back past a compaction", ctx do
      write(ctx, [
        said("u1", nil, "Count the trees"),
        reply("a1", "u1", "Nineteen"),
        said("u2", "a1", "Plant two more"),
        reply("a2", "u2", "Planted"),
        row("b1", nil, %{type: "system", subtype: "compact_boundary", logicalParentUuid: "a2"}),
        row("s1", "b1", %{type: "user", isCompactSummary: true, message: %{content: "So far"}}),
        said("u3", "s1", "And water them"),
        reply("a3", "u3", "Watered"),
        said("u4", "a3", "Then rest"),
        reply("a4", "u4", "Resting")
      ])

      assert point(ctx, "u4") == {:ok, place("u4", "a3", 1)}
      assert point(ctx, "u3") == {:ok, %{place("u3", "a2", 2) | itself: false}}
      assert point(ctx, "u2") == {:ok, %{place("u2", "a1", 3) | itself: false}}
    end

    test "a message that was taken back is no longer there, and its turn is not counted", ctx do
      write(ctx, [
        said("u1", nil, "Count the trees"),
        reply("a1", "u1", "Nineteen"),
        said("u2", "a1", "Plant two more"),
        reply("a2", "u2", "Planted"),
        said("u3", "a1", "Prune them"),
        reply("a3", "u3", "Pruned")
      ])

      assert point(ctx, "u2") == @gone
      assert point(ctx, "u3") == {:ok, place("u3", "a1", 1)}
      assert point(ctx, "u1") == {:ok, place("u1", nil, 2)}
    end

    test "only a message of the owner's that opened a turn is one to go back to", ctx do
      peer = %{kind: "peer", name: "shelf", body: "How many trees?"}
      midway = %{type: "queued_command", prompt: "Count twice", commandMode: "prompt"}

      write(ctx, [
        said("u1", nil, "Count the trees"),
        reply("a1", "u1", "Nineteen"),
        row("p1", "a1", %{type: "user", isMeta: true, origin: peer, message: %{content: "How"}}),
        reply("a2", "p1", "Nineteen"),
        said("c1", "a2", "<command-name>/shelf</command-name>"),
        said("u2", "c1", "Plant two more"),
        row("q1", "u2", %{type: "attachment", attachment: midway}),
        reply("a3", "q1", "Planted")
      ])

      for not_it <- ~w(p1 c1 q1), do: assert(point(ctx, not_it) == @gone, not_it)
      assert point(ctx, "u2") == {:ok, place("u2", "a2", 1)}
      # Another session's turn goes too, and is none of the owner's.
      assert point(ctx, "u1") == {:ok, place("u1", nil, 2)}
    end

    test "a helper's rows are no reply of the session's", ctx do
      write(ctx, [
        said("u1", nil, "Count the trees"),
        reply("a1", "u1", "Nineteen"),
        row("h1", "a1", %{type: "assistant", isSidechain: true, message: %{content: []}}),
        said("u2", "a1", "Plant two more")
      ])

      assert point(ctx, "u2") == {:ok, place("u2", "a1", 1)}
    end

    test "a message that came with files is found by the ID that history gives it", ctx do
      picture = %{type: "image", source: %{type: "base64", media_type: "image/png", data: "AA=="}}
      body = [picture, %{type: "text", text: "Count these"}]

      write(ctx, [
        said("u1", nil, "Count the trees"),
        reply("a1", "u1", "Nineteen"),
        row("u2", "a1", %{type: "user", message: %{content: body}})
      ])

      {:ok, %{items: items}} = History.page(ctx.task, :phone, %{}, ctx.opts)
      assert %{kind: "user", attachments: [_picture], item_id: id} = List.last(items)
      assert ClaudeRewind.point(ctx.task, id, ctx.opts) == {:ok, place("u2", "a1", 1)}
    end

    # Each message's parent is looked for by itself, so what was taken back earlier costs the
    # later ones nothing.
    test "what was taken back stays so, however much of it there is", ctx do
      write(ctx, [
        said("u1", nil, "Count the trees"),
        reply("a1", "u1", "Nineteen"),
        said("u2", "a1", "Plant two more"),
        {:hole, 35},
        reply("a2", "u2", "Planted"),
        said("u3", "a1", "Prune them"),
        reply("a3", "u3", "Pruned"),
        said("u4", "a3", "Water them"),
        {:hole, 35},
        reply("a4", "u4", "Watered"),
        said("u5", "a3", "Rest now"),
        reply("a5", "u5", "Resting")
      ])

      assert point(ctx, "u5") == {:ok, place("u5", "a3", 1)}
      assert point(ctx, "u3") == {:ok, place("u3", "a1", 2)}
      assert point(ctx, "u2") == @gone
      # A copy goes on from the same conversation, and history shows it.
      kept = ["Count the trees", "Nineteen", "Prune them", "Pruned"]
      assert shown(ctx) == kept ++ ["Rest now", "Resting"]
    end

    # Claude Code would go back to any reply it is told of, one that was taken back too. So where
    # a parent is too far to be found, no place is given. History shows what may still be said.
    test "a message whose parent is farther than is looked for is no place to go back to", ctx do
      write(ctx, [
        said("u1", nil, "Count the trees"),
        reply("a1", "u1", "Nineteen"),
        said("u2", "a1", "Plant two more"),
        {:hole, 65},
        reply("a2", "u2", "Planted"),
        said("u3", "a1", "Prune them"),
        reply("a3", "u3", "Pruned")
      ])

      for message <- ~w(u3 u2 u1), do: assert(point(ctx, message) == @gone, message)
      assert {:ok, %{items: items}} = History.page(ctx.task, :phone, %{}, ctx.opts)
      assert List.last(items).text == "Pruned"
    end

    test "parents that the file does not hold are looked for only so long in one read", ctx do
      write(ctx, [
        said("u1", nil, "Count the trees"),
        reply("a1", "u1", "Nineteen"),
        {:hole, 40},
        said("u2", "gone", "Plant two more"),
        reply("a2", "u2", "Planted"),
        said("u3", "lost", "Prune them"),
        reply("a3", "u3", "Pruned"),
        said("u4", "away", "Water them"),
        reply("a4", "u4", "Watered")
      ])

      assert point(ctx, "u4") == {:ok, place("u4", "a3", 1)}
      assert point(ctx, "u3") == {:ok, place("u3", "a2", 2)}
      for message <- ~w(u2 u1), do: assert(point(ctx, message) == @gone, message)
      assert hd(shown(ctx)) == "Count the trees"
    end

    test "a transcript that is not there says so", ctx do
      assert ClaudeRewind.point(ctx.task, "item", ctx.opts) == {:error, :history_unavailable}
    end
  end

  describe "in Codex" do
    setup do
      home = SafeRm.make_tmp_dir!("codex-rewind")
      on_exit(fn -> SafeRm.rm_rf!(home) end)
      exe = PagedCodex.install!(home, "thread-1")

      opts =
        [
          worker: start_supervised!({WorkerManager, name: nil}),
          home: home,
          user: "owner",
          path: "/bin:/usr/bin",
          system_root: home,
          find_executable: fn name -> if name == "codex", do: exe end
        ] ++ CodexReaders.start!()

      task = %{agent: "codex", task_id: "t", native_id: "thread-1", cwd: nil, source_path: "/r"}
      %{home: home, opts: opts, task: task}
    end

    test "it is the message's turn, the first one too, however long the turns are", ctx do
      steps = for n <- 1..60, do: {"turn-2", words("agentMessage", "m#{n}")}

      PagedCodex.write!(
        ctx.home,
        [{"turn-1", asked("u1")}, {"turn-1", words("agentMessage", "r1")}] ++
          [{"turn-2", asked("u2")}, {"turn-2", asked("s2")} | steps] ++ [{"turn-3", asked("u3")}]
      )

      assert thread_point(ctx, "u3") == {:ok, turn("turn-3", 1)}
      assert thread_point(ctx, "u2") == {:ok, turn("turn-2", 2)}
      assert thread_point(ctx, "u1") == {:ok, turn("turn-1", 3)}
      # One sent into its turn as it ran, a reply, and one that is not there.
      for not_it <- ~w(s2 m7 u9), do: assert(thread_point(ctx, not_it) == @gone, not_it)
    end

    test "a turn that another session or nobody opened is none of the owner's", ctx do
      shelf = %{task_id: "shelf", title: "Shelf", agent: "codex", kind: "message"}
      from = SessionMessage.wrap(shelf, "How many trees?")

      PagedCodex.write!(ctx.home, [
        {"turn-1", asked("u1")},
        {"turn-2", asked("p2", from)},
        {"turn-3", words("contextCompaction", "c3")},
        {"turn-4", asked("u4")}
      ])

      assert thread_point(ctx, "p2") == @gone
      assert thread_point(ctx, "u1") == {:ok, turn("turn-1", 2)}
    end

    test "a thread Codex keeps in the earlier way can only be copied", ctx do
      earlier!(ctx.home, [
        {"turn-1", [asked("u1"), words("agentMessage", "r1")]},
        {"turn-2", [asked("u2")]}
      ])

      for {item, turns} <- [{"u2", 1}, {"u1", 2}] do
        assert thread_point(ctx, item) ==
                 {:ok, %{turn("turn-#{3 - turns}", turns) | itself: false}}
      end
    end

    # It would copy the whole thread, and not say that it knows of no such place.
    test "a Codex from before it could go back gives no place", ctx do
      earlier!(ctx.home, [{"turn-1", [asked("u1")]}, {"turn-2", [asked("u2")]}], %{})
      assert thread_point(ctx, "u2") == @gone
    end

    # Codex gives no files back, so a look asks it for none.
    test "a look tells of the conversation alone", ctx do
      scope = %{opts: [vendor_opts: ctx.opts, home: ctx.home]}
      PagedCodex.write!(ctx.home, [{"turn-1", asked("u1")}, {"turn-2", asked("u2")}])

      assert Rewind.look(scope, ctx.task, "u1") ==
               {:ok, %{conversation: "itself", turns: 2, files: nil}}
    end
  end

  # A Codex that gives the thread in whole turns, as it does one from before it kept items. One
  # older than that has no word for how it keeps it.
  defp earlier!(home, turns, kept \\ %{"historyMode" => "legacy"}) do
    turns = for {id, items} <- Enum.reverse(turns), do: %{"id" => id, "items" => items}

    said = %{
      "thread/read" => %{"thread" => Map.put(kept, "id", "thread-1")},
      "thread/turns/list" => %{"data" => turns, "nextCursor" => nil}
    }

    answers =
      for {{method, answer}, n} <- Enum.with_index(said) do
        file = Path.join(home, "answer-#{n}")
        File.write!(file, Jason.encode!(answer))
        ~s|*'"#{method}"'*) printf '{"id":%s,"result":%s}\\n' "$id" "$(cat '#{file}')" ;;|
      end

    File.write!(Path.join(home, "codex"), """
    #!/bin/sh
    while IFS= read -r line; do
      id=${line#*'"id":'}; id=${id%%[!0-9]*}
      case "$line" in
        *'"initialized"'*) ;;
        *'"initialize"'*) echo '{"id":1,"result":{"userAgent":"codex-cli/0.180.0"}}' ;;
        #{Enum.join(answers, "\n    ")}
      esac
    done
    """)
  end

  defp thread_point(ctx, item), do: CodexRewind.point(ctx.task, item, ctx.opts)
  defp turn(id, turns), do: %{message: id, to: id, by: :driver, itself: true, turns: turns}

  defp asked(id, text \\ "Count the crates"),
    do: %{
      "type" => "userMessage",
      "id" => id,
      "content" => [%{"type" => "text", "text" => text}]
    }

  defp words(type, id), do: %{"type" => type, "id" => id, "text" => "Twelve"}

  # A message's item is named by its row and its place in that.
  defp point(ctx, row), do: ClaudeRewind.point(ctx.task, item_id(row), ctx.opts)

  defp item_id(row) do
    said = %{"uuid" => row, "type" => "user", "message" => %{"content" => "Any"}}
    [%{item_id: id}] = Items.items(said, :desktop, %{})
    id
  end

  defp place(message, reply, turns),
    do: %{message: message, to: reply, by: :launch, itself: true, turns: turns}

  # The rows, and MiB of nothing between some of them: a line too long to be read, which the
  # file holds as a hole.
  defp write(ctx, rows) do
    {:ok, fd} = :file.open(ctx.path, [:write, :raw, :binary])

    try do
      for row <- rows, do: :ok = put(fd, row, ctx)
    after
      :ok = :file.close(fd)
    end
  end

  defp put(fd, {:hole, mib}, _ctx) do
    {:ok, _end} = :file.position(fd, {:cur, mib * 1_048_576})
    :file.write(fd, "\n")
  end

  defp put(fd, row, ctx), do: :file.write(fd, line(row, ctx))

  # The words of the whole history. A page reads only so much of the file.
  defp shown(ctx, request \\ %{}, later \\ [], left \\ 20) when left > 0 do
    {:ok, page} = History.page(ctx.task, :phone, request, ctx.opts)
    words = for(%{text: text} <- page.items, do: text) ++ later

    case page.next_cursor do
      nil -> words
      cursor -> shown(ctx, %{"cursor" => cursor}, words, left - 1)
    end
  end

  defp line({uuid, parent, body}, ctx) do
    place = %{sessionId: @id, uuid: uuid, parentUuid: parent, cwd: ctx.task.cwd}
    Jason.encode!(Map.merge(body, place)) <> "\n"
  end

  defp said(uuid, parent, text),
    do: row(uuid, parent, %{type: "user", message: %{content: text}})

  defp reply(uuid, parent, text) do
    body = [%{type: "text", text: text}]
    row(uuid, parent, %{type: "assistant", message: %{content: body}})
  end

  defp row(uuid, parent, body), do: {uuid, parent, body}
end
