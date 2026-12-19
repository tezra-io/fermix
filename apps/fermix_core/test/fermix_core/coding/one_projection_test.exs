defmodule FermixCore.Coding.OneProjectionTest do
  @moduledoc """
  A live item and the same item read from history are one item: the same
  kind, the same `item_id` and the same fields, so an app keeps what it
  followed live and never reloads a turn to match it to its history.
  """
  use ExUnit.Case, async: true
  alias FermixCoding.Claude
  alias FermixCoding.Codex
  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.History
  alias FermixTestSupport.SafeRm

  @id "70000000-0000-4000-8000-000000000001"
  # What only the live view can say: where its stream stands, a step still
  # running, and how many calls a helper has made so far.
  @live_only ["seq", "phase", "status", "calls"]
  # How the turn stands now, which only the live view says.
  @live_kinds ["progress", "usage"]

  setup do
    root = SafeRm.make_tmp_dir!("code-one-projection")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    %{root: root}
  end

  test "a Claude turn shows live as its transcript shows it", ctx do
    frames = [
      assistant("a-1", [%{"type" => "text", "text" => "Looking at the parser."}]),
      assistant("a-2", [use("e1", "Edit", %{"file_path" => "/p/src/tip.ex", "old_string" => "a"})]),
      assistant("a-3", [use("b1", "Bash", %{"command" => "mix test", "description" => "Run"})]),
      assistant("a-4", [
        use("h1", "Agent", %{"description" => "Find it", "subagent_type" => "Explore"})
      ]),
      assistant("a-5", [use("t1", "TodoWrite", %{"todos" => [todo("Fix", "in_progress")]})]),
      user("u-1", [result("e1", false)], nil),
      user("u-2", [result("b1", true)], nil),
      user("u-3", [result("h1", false)], %{
        "status" => "completed",
        "agentId" => "a0",
        "agentType" => "Explore",
        "totalToolUseCount" => 3
      }),
      user("u-4", [result("t1", false)], nil),
      assistant("a-6", [%{"type" => "text", "text" => "Fixed."}])
    ]

    driver = %{Claude.new(%{"cwd" => ctx.root, "session_id" => @id}) | stage: :running}
    live = followed(frames, driver, &Claude.native/2)

    file = Path.join([ctx.root, "projects/project", @id <> ".jsonl"])
    File.mkdir_p!(Path.dirname(file))
    prompt = %{"type" => "user", "uuid" => "turn-1", "message" => %{"content" => "Fix it"}}
    rows = [prompt | Enum.map(frames, &transcript/1)]
    File.write!(file, Enum.map_join(rows, "", &(Jason.encode!(&1) <> "\n")))

    task = %{
      task_id: "t",
      account_id: "me",
      native_id: @id,
      agent: "claude",
      source_path: file,
      cwd: nil
    }

    for client <- [:desktop, :phone] do
      assert {:ok, %{items: items}} =
               History.page(task, client, %{}, claude_config_dir: ctx.root, reference: key())

      same!(live[client], items)
    end
  end

  test "a Codex turn shows live as its thread shows it", ctx do
    command = %{
      "type" => "commandExecution",
      "id" => "c1",
      "command" => "/bin/zsh -lc 'mix test'"
    }

    change = %{"type" => "fileChange", "id" => "f1", "changes" => [%{"path" => "/p/src/tip.ex"}]}
    tool = %{"type" => "mcpToolCall", "id" => "x1", "server" => "docs", "tool" => "search"}

    helper = %{
      "type" => "subAgentActivity",
      "agentThreadId" => "helper-1",
      "agentPath" => "/r/count"
    }

    done = [
      %{"type" => "reasoning", "id" => "rs1", "summary" => ["Plan it", "Check it"]},
      %{"type" => "agentMessage", "id" => "m1", "text" => "Running the suite."},
      Map.merge(command, %{"status" => "completed", "exitCode" => 0}),
      Map.put(change, "status", "completed"),
      Map.put(tool, "status", "completed"),
      Map.merge(helper, %{"id" => "s1", "kind" => "started"}),
      Map.merge(helper, %{"id" => "s2", "kind" => "completed"}),
      %{"type" => "plan", "id" => "p1", "text" => "1. Fix"},
      %{"type" => "contextCompaction", "id" => "k1"}
    ]

    frames =
      [
        codex("item/started", %{
          "item" => %{"type" => "reasoning", "id" => "rs1", "summary" => []}
        }),
        codex("item/reasoning/summaryTextDelta", %{
          "itemId" => "rs1",
          "summaryIndex" => 0,
          "delta" => "Plan"
        }),
        codex("item/reasoning/summaryTextDelta", %{
          "itemId" => "rs1",
          "summaryIndex" => 1,
          "delta" => "Check"
        }),
        codex("item/agentMessage/delta", %{"itemId" => "m1", "delta" => "Running"}),
        codex("item/started", %{"item" => Map.put(command, "status", "inProgress")}),
        codex("item/started", %{"item" => Map.put(change, "status", "inProgress")}),
        codex("item/started", %{"item" => Map.put(tool, "status", "inProgress")}),
        codex("item/started", %{"item" => Map.merge(helper, %{"id" => "s1", "kind" => "started"})}),
        codex("turn/diff/updated", %{"diff" => "diff --git a/src/tip.ex b/src/tip.ex\n"})
      ] ++ Enum.map(done, &codex("item/completed", %{"item" => &1}))

    driver = %{
      Codex.new(%{"cwd" => ctx.root})
      | stage: :running,
        thread: "session",
        turn: "turn-1"
    }

    live = followed(frames, driver, &Codex.native/2)

    owner = %{
      "type" => "userMessage",
      "id" => "u1",
      "content" => [%{"type" => "text", "text" => "Fix"}]
    }

    opts = codex_history(ctx.root, %{"id" => "turn-1", "items" => [owner | done]})
    task = %{task_id: "t", account_id: "me", native_id: "session", agent: "codex", cwd: nil}

    for client <- [:desktop, :phone] do
      assert {:ok, %{items: items}} = History.page(task, client, %{}, opts)
      same!(live[client], items)
    end
  end

  # Every history item but the owner's own words, which the live view never
  # shows (only an accepted steer enters it), is in the live view under its
  # kind and ID, in the order history gives, with history's fields. A helper's
  # start and end are two history items under one ID and one live item.
  defp same!(stream, history) do
    shown = for item <- Enum.reverse(stream.items), item["kind"] not in @live_kinds, do: item
    heard = for item <- history, item.kind != "user", do: stringified(item)
    keys = heard |> Enum.map(&{&1["kind"], &1["item_id"]}) |> Enum.uniq()
    assert Enum.map(shown, &{&1["kind"], &1["item_id"]}) == keys

    for {kind, id} <- keys do
      told =
        heard
        |> Enum.filter(&(&1["kind"] == kind and &1["item_id"] == id))
        |> Enum.reduce(&Map.merge(&2, &1))
        |> Map.delete("turn_ref")

      item = Enum.find(shown, &(&1["kind"] == kind and &1["item_id"] == id))
      assert Map.take(item, Map.keys(told)) == told, "#{inspect(item)} against #{inspect(told)}"
      assert (Map.keys(item) -- Map.keys(told)) -- @live_only == [], "#{kind}: #{inspect(item)}"
    end
  end

  defp key, do: %{key: :crypto.strong_rand_bytes(32), aad: "one-owner"}

  defp stringified(item), do: item |> Jason.encode!() |> Jason.decode!()

  # What the live view keeps of a turn, as `Live` hands each item a driver
  # reports to the turn's view.
  defp followed(frames, driver, native) do
    {_, view} =
      Enum.reduce(frames, {driver, %{}}, fn frame, {s, view} ->
        assert {:ok, next, events} = native.(s, frame)
        {next, Enum.reduce(events, view, &viewed/2)}
      end)

    view
  end

  defp viewed({:event, %{"type" => "item", "kind" => "user"}}, view), do: view
  defp viewed({:event, %{"type" => "item"} = item}, view), do: Activity.append(view, item)
  defp viewed(_, view), do: view

  defp assistant(uuid, content),
    do: %{
      "type" => "assistant",
      "uuid" => uuid,
      "session_id" => @id,
      "parent_tool_use_id" => nil,
      "timestamp" => "2026-12-18T04:29:36.955Z",
      "message" => %{"role" => "assistant", "model" => "claude-test", "content" => content}
    }

  defp user(uuid, content, answer),
    do:
      Map.reject(
        %{
          "type" => "user",
          "uuid" => uuid,
          "session_id" => @id,
          "parent_tool_use_id" => nil,
          "timestamp" => "2026-12-18T04:30:36.000Z",
          "tool_use_result" => answer,
          "message" => %{"role" => "user", "content" => content}
        },
        fn {_, value} -> is_nil(value) end
      )

  defp use(id, name, input),
    do: %{"type" => "tool_use", "id" => id, "name" => name, "input" => input}

  defp result(id, error?),
    do: %{"type" => "tool_result", "tool_use_id" => id, "is_error" => error?}

  defp todo(text, status), do: %{"content" => text, "status" => status, "activeForm" => text}

  # The row Claude Code writes to its transcript for a frame it streams.
  defp transcript(frame) do
    row = Map.drop(frame, ["session_id", "parent_tool_use_id", "tool_use_result"])
    row = Map.put(row, "sessionId", frame["session_id"])

    if Map.has_key?(frame, "tool_use_result"),
      do: Map.put(row, "toolUseResult", frame["tool_use_result"]),
      else: row
  end

  defp codex(method, params),
    do: %{
      "method" => method,
      "params" => Map.merge(%{"threadId" => "session", "turnId" => "turn-1"}, params)
    }

  defp codex_history(home, turn) do
    turns = Path.join(home, "turns.json")
    File.write!(turns, Jason.encode!(%{"data" => [turn], "nextCursor" => nil}))
    stub = Path.join(home, "codex")

    File.write!(stub, """
    #!/bin/sh
    set -eu
    if [ "$1" = --version ]; then echo 'codex-cli 0.178.0'; exit 0; fi
    IFS= read -r initialize
    echo '{"id":1,"result":{"userAgent":"codex-cli/0.178.0"}}'
    IFS= read -r initialized
    while IFS= read -r line; do
      id=$(printf '%s' "$line" | sed -E 's/^[{]"id":([0-9]+).*/\\1/')
      case "$line" in
        *'"thread/read"'*) echo "{\\"id\\":$id,\\"result\\":{\\"thread\\":{\\"id\\":\\"session\\"}}}" ;;
        *'"thread/turns/list"'*) printf '{"id":%s,"result":%s}\\n' "$id" "$(cat #{turns})" ;;
        *) exit 1 ;;
      esac
    done
    """)

    File.chmod!(stub, 0o700)

    [
      worker: start_supervised!({FermixCore.Coding.Executor.WorkerManager, name: nil}),
      home: home,
      user: "owner",
      path: "/bin:/usr/bin",
      find_executable: fn name -> if name == "codex", do: stub end,
      codex_home: Path.join(home, "codex-state"),
      reference: key()
    ]
  end
end
