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
  alias FermixTestSupport.CodexReaders
  alias FermixTestSupport.PagedCodex
  alias FermixTestSupport.SafeRm

  @id "70000000-0000-4000-8000-000000000001"
  # What only the live view can say: where its stream stands, a step still
  # running, and how many calls a helper has made so far.
  @live_only ["seq", "phase", "status", "calls"]
  # How the turn stands now, which only the live view says.
  @live_kinds ["progress", "usage"]
  @question %{"question" => "Pine or oak?", "options" => [%{"label" => "Pine"}]}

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
      user("u-1", [result("e1", false)], %{
        "filePath" => Path.join(ctx.root, "src/tip.ex"),
        "structuredPatch" => [patch(~w(-a +b +c +d +e +f))]
      }),
      user("u-2", [result("b1", true)], nil),
      user("u-3", [result("h1", false)], %{
        "status" => "completed",
        "agentId" => "a0",
        "agentType" => "Explore",
        "totalToolUseCount" => 3
      }),
      user("u-4", [result("t1", false)], nil),
      assistant("a-6", [use("b2", "Bash", %{"command" => "git push"})]),
      unfinished("u-5", "b2", %{
        "non_execution_kind" => "permission-rule",
        "call_ended" => "refused",
        "permission_decision" => %{"decision" => "reject", "source" => "user_reject"}
      }),
      assistant("a-7", [use("h2", "Agent", %{"description" => "Look again"})]),
      unfinished("u-6", "h2", %{
        "non_execution_kind" => "user-rejected",
        "call_ended" => "refused"
      }),
      assistant("a-7b", [use("b4", "Bash", %{"command" => "rm -r build"})]),
      unfinished("u-6b", "b4", %{
        "non_execution_kind" => "permission-rule",
        "permission_decision" => %{
          "decision" => "reject",
          "source" => "user_reject",
          "reason_type" => "rule"
        }
      }),
      assistant("a-8", [use("b3", "Bash", %{"command" => "sleep 45"})]),
      unfinished("u-7", "b3", %{
        "non_execution_kind" => "user-rejected",
        "call_ended" => "stopped_during_run"
      }),
      assistant("a-9", [%{"type" => "text", "text" => "Fixed."}]),
      assistant("a-10", [use("w1", "Write", %{"file_path" => Path.join(ctx.root, ".env")})]),
      user("u-8", [result("w1", false)], %{
        "type" => "create",
        "filePath" => Path.join(ctx.root, ".env"),
        "content" => "TOKEN=invented\n",
        "structuredPatch" => []
      }),
      assistant("a-11", [use("q1", "AskUserQuestion", %{"questions" => [@question]})]),
      user("u-9", [result("q1", false)], %{
        "questions" => [@question],
        "answers" => %{"Pine or oak?" => "Pine"},
        "annotations" => %{"Pine or oak?" => %{"notes" => "thin"}}
      })
    ]

    driver = %{Claude.new(%{"cwd" => ctx.root, "session_id" => @id}) | stage: :running}
    live = followed(frames, driver, &Claude.native/2)

    ended = for %{"status" => status} = item <- live.desktop.items, do: {item["item_id"], status}

    for step <- [
          {"b1", "failed"},
          {"b2", "declined"},
          {"h2", "declined"},
          {"b4", "failed"},
          {"b3", "stopped"}
        ],
        do: assert(Enum.count(ended, &(&1 == step)) == 2, inspect({step, ended}))

    file = Path.join([ctx.root, "projects/project", @id <> ".jsonl"])
    File.mkdir_p!(Path.dirname(file))
    prompt = %{"type" => "user", "uuid" => "turn-1", "message" => %{"content" => "Fix it"}}
    rows = [prompt | Enum.map(frames, &transcript/1)]
    File.write!(file, Enum.map_join(rows, "", &(Jason.encode!(&1) <> "\n")))

    task = %{
      task_id: "t",
      native_id: @id,
      agent: "claude",
      source_path: file,
      cwd: ctx.root
    }

    for client <- [:desktop, :phone] do
      assert {:ok, %{items: items}} =
               History.page(task, client, %{}, claude_config_dir: ctx.root, reference: key())

      same!(live[client], items)
      assert [%{lines: [_ | _], more: true}, %{withheld: true}] = edits(items)

      assert [%{answers: ["Pine"], note: "thin"}] =
               Enum.find_value(items, & &1[:questions])
    end
  end

  test "a Codex turn shows live as its thread shows it", ctx do
    command = %{
      "type" => "commandExecution",
      "id" => "c1",
      "command" => "/bin/zsh -lc 'mix test'"
    }

    change = %{
      "type" => "fileChange",
      "id" => "f1",
      "changes" => [
        %{
          "path" => Path.join(ctx.root, "src/tip.ex"),
          "kind" => %{"type" => "update", "move_path" => nil},
          "diff" => "@@ -1,1 +1,5 @@\n-a\n+b\n+c\n+d\n+e\n+f\n"
        },
        %{
          "path" => Path.join(ctx.root, ".env"),
          "kind" => %{"type" => "add"},
          "diff" => "TOKEN=invented\n"
        }
      ]
    }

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
      Codex.new(%{"cwd" => ctx.root, "extra_folders" => []})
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
    task = %{task_id: "t", native_id: "session", agent: "codex", cwd: ctx.root}

    for client <- [:desktop, :phone] do
      assert {:ok, %{items: items}} = History.page(task, client, %{}, opts)
      same!(live[client], items)
      assert [%{lines: [_ | _], more: true}, %{withheld: true}] = edits(items)
    end
  end

  # Every history item but the owner's own words, which the live view shows
  # as they were sent and without an ID, is in the live view under its
  # kind and ID, in the order history gives, with history's fields. A helper's
  # start and end are two history items under one ID and one live item. Only
  # history has the handles that open a step's output and its changed files.
  defp same!(stream, history) do
    # How a streamed text grew stays in the view: a snapshot takes it out.
    shown =
      for item <- Enum.reverse(stream.items),
          item["kind"] not in @live_kinds,
          do: item |> Map.delete("marks") |> stringified()

    heard = for item <- history, item.kind != "user", do: item |> unopened() |> stringified()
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

  defp unopened(%{change: %{files: files}} = item),
    do: put_in(item.change.files, Enum.map(files, &Map.delete(&1, :file_id)))

  defp unopened(item), do: item

  defp edits(items), do: for(%{change: change} <- items, file <- change.files, do: file)
  defp patch(lines), do: %{"oldStart" => 1, "newStart" => 1, "lines" => lines}

  defp key, do: %{key: :crypto.strong_rand_bytes(32), aad: "one-owner"}

  # As the worker's pipe and an app's line carry it.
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

  # A step that did not run to its end, as Claude Code 2.1.355 streams it.
  defp unfinished(uuid, id, said) do
    frame = user(uuid, [result(id, true)], "User rejected tool use")
    Map.put(frame, "tool_result_meta", [Map.put(said, "id", id)])
  end

  defp todo(text, status), do: %{"content" => text, "status" => status, "activeForm" => text}

  @meta %{
    "non_execution_kind" => "toolDenialKind",
    "call_ended" => "toolCallEnded",
    "permission_decision" => "permissionDecision"
  }

  defp camel({"reason_type", value}), do: {"reasonType", value}
  defp camel(pair), do: pair

  # The row Claude Code writes to its transcript for a frame it streams.
  defp transcript(frame) do
    streamed = ["session_id", "parent_tool_use_id", "tool_use_result", "tool_result_meta"]
    [said] = Map.get(frame, "tool_result_meta", [%{}])

    kept =
      for {key, value} <- Map.delete(said, "id"), into: %{} do
        {@meta[key], if(is_map(value), do: Map.new(value, &camel/1), else: value)}
      end

    row = frame |> Map.drop(streamed) |> Map.merge(kept)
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
    stub = PagedCodex.install!(home, "session")
    PagedCodex.write!(home, for(item <- turn["items"], do: {turn["id"], item}))

    [
      worker: start_supervised!({FermixCore.Coding.Executor.WorkerManager, name: nil}),
      home: home,
      user: "owner",
      path: "/bin:/usr/bin",
      find_executable: fn name -> if name == "codex", do: stub end,
      codex_home: Path.join(home, "codex-state"),
      system_root: home,
      reference: key()
    ] ++ CodexReaders.start!()
  end
end
