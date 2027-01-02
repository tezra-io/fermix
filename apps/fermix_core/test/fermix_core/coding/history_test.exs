defmodule FermixCore.Coding.HistoryTest do
  use ExUnit.Case, async: true
  alias FermixCoding.AttachedFiles
  alias FermixCoding.Claude
  alias FermixCoding.Codex
  alias FermixCore.Coding.Executor.ClaudeTranscript
  alias FermixCore.Coding.Executor.History
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.CodexReaders
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  @id "70000000-0000-4000-8000-000000000001"
  @secret "hidden-for-test"
  setup do
    root = SafeRm.make_tmp_dir!("code-history")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    dir = Path.join(root, "projects/project")
    File.mkdir_p!(dir)
    file = Path.join(dir, @id <> ".jsonl")

    task = %{
      task_id: "t",
      native_id: @id,
      agent: "claude",
      source_path: file,
      cwd: nil
    }

    key = %{key: :crypto.strong_rand_bytes(32), aad: "one-owner"}
    %{task: task, root: root, opts: [claude_config_dir: root, reference: key]}
  end

  test "raw reasoning never enters a projection and a public summary is desktop detail only" do
    item = %{"type" => "reasoning", "content" => [@secret], "summary" => ["Checking constraints"]}
    assert Codex.items(item, :phone) == []
    assert [%{kind: "summary", text: "Checking constraints"}] = Codex.items(item, :desktop)
    refute inspect(Codex.items(item, :desktop)) =~ @secret

    assert [%{kind: "reply", text: "Answer"}] =
             Codex.items(%{"type" => "agentMessage", "text" => "Answer"}, :phone)

    command = %{
      "type" => "commandExecution",
      "status" => "completed",
      "aggregatedOutput" => @secret,
      "command" => "mix test"
    }

    refute inspect(Codex.items(command, :phone)) =~ @secret
    assert [%{kind: "command", status: "completed"}] = Codex.items(command, :phone)

    for {native, shown} <- [
          {"inProgress", "running"},
          {"failed", "failed"},
          {"declined", "declined"},
          {"canceled", "stopped"},
          {"interrupted", "stopped"}
        ] do
      assert [%{status: ^shown}] = Codex.items(%{command | "status" => native}, :phone)
    end

    for native <- [nil, "succeeded", 7] do
      assert [item] = Codex.items(%{command | "status" => native}, :phone)
      refute Map.has_key?(item, :status)
    end
  end

  test "a Codex command reads as Codex shows it only when its shell wrapper is exact" do
    shown = fn text ->
      item = %{"type" => "commandExecution", "status" => "completed", "command" => text}
      [%{command: command}] = Codex.items(item, :desktop)
      command
    end

    inner = "PYTHONDONTWRITEBYTECODE=1 python3 -m unittest -q"
    assert shown.("/bin/zsh -lc '#{inner}'") == inner
    assert shown.("/bin/bash -lc 'make test\n  && make lint'") == "make test\n  && make lint"

    for kept <- [
          "/bin/zsh -lc 'echo '\\''hi'\\'''",
          ~s(/bin/zsh -lc "echo hi"),
          "/tmp/zsh -lc 'echo hi'",
          "/bin/zsh -c 'echo hi'",
          "/bin/zsh -lc 'echo hi' && rm x",
          "/bin/zsh -lc ''",
          "mix test"
        ] do
      assert shown.(kept) == kept
    end
  end

  test "a new managed thread can read its native transcript by exact id before the watcher has observed its filename",
       ctx do
    body =
      Jason.encode!(%{
        sessionId: @id,
        cwd: ctx.root,
        type: "assistant",
        message: %{content: "Done"}
      }) <> "\n"

    File.write!(ctx.task.source_path, body)
    task = Map.merge(ctx.task, %{source_path: nil, cwd: ctx.root})

    assert {:ok, %{items: [%{kind: "reply", text: "Done"}]}} =
             History.page(task, :phone, %{}, ctx.opts)

    assert {:error, _} =
             History.page(%{task | cwd: "/different"}, :phone, %{}, ctx.opts)
  end

  test "command output requires a separate capability and a changed native result expires it",
       ctx do
    key = %{key: :crypto.strong_rand_bytes(32), aad: "one owner"}

    msg = fn text ->
      body = [%{type: "tool_result", tool_use_id: "call1", content: text}]
      Jason.encode!(%{type: "user", sessionId: @id, message: %{content: body}}) <> "\n"
    end

    File.write!(ctx.task.source_path, msg.("private output"))
    opts = [claude_config_dir: ctx.root, reference: key]
    assert {:ok, %{items: [%{output_id: id} = row]}} = History.page(ctx.task, :phone, %{}, opts)
    refute inspect(row) =~ "private output"
    assert {:ok, %{bytes: "private output"}} = History.output(ctx.task, key, id, opts)
    File.write!(ctx.task.source_path, msg.("new output"))
    assert {:error, :output_changed} = History.output(ctx.task, key, id, opts)
  end

  # The type is Fermix's, from Claude Code's own tag; the words are Claude
  # Code's, one bounded line. A row is never a reply, and raises no notice.
  test "a saved provider rejection is a warning with Claude Code's type and words, never a reply" do
    words = "Failed to authenticate: OAuth session expired and could not be refreshed"

    row = fn extra, text ->
      Map.merge(
        %{
          "type" => "assistant",
          "isApiErrorMessage" => true,
          "message" => %{
            "model" => "<synthetic>",
            "content" => [%{"type" => "text", "text" => text}]
          }
        },
        extra
      )
    end

    for client <- [:phone, :desktop] do
      assert Claude.items(row.(%{"error" => "authentication_failed"}, words), client) ==
               [
                 %{
                   kind: "warning",
                   status: "failed",
                   failure: "signed_out",
                   vendor_message: words
                 }
               ]

      assert [%{failure: "rate_limited", vendor_message: "Rate limited"}] =
               Claude.items(row.(%{"error" => "rate_limit"}, "Rate\nlimited"), client)

      assert Claude.items(row.(%{}, " "), client) == [%{kind: "warning", status: "failed"}]
    end
  end

  # The row Claude Code 2.1.353 saved in its session for a login it could not
  # refresh, as captured (ids, time and folder invented).
  test "the row Claude Code saves for an expired login reads as a sign-out warning in its words" do
    [row] =
      "../../fixtures/harness/claude_2_1_353_transcript_login_expired.jsonl"
      |> Path.expand(__DIR__)
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)

    words = "Failed to authenticate: OAuth session expired and could not be refreshed"

    for client <- [:phone, :desktop] do
      assert [%{item_id: id} = item] = Claude.items(row, client)
      assert is_binary(id)

      assert Map.delete(item, :item_id) ==
               %{kind: "warning", status: "failed", failure: "signed_out", vendor_message: words}
    end
  end

  test "a Claude step names its command and its file on the desktop only" do
    use = fn name, input ->
      block = %{"type" => "tool_use", "id" => "u1", "name" => name, "input" => input}
      %{"type" => "assistant", "message" => %{"content" => [block]}}
    end

    bash = use.("Bash", %{"command" => "mix test", "description" => "Run the suite"})
    edit = use.("Edit", %{"file_path" => "/project/src/tip.ex", "old_string" => @secret})
    notebook = use.("NotebookEdit", %{"notebook_path" => "/project/a.ipynb"})

    assert Claude.items(bash, :desktop) == [
             %{
               kind: "command",
               name: "Bash",
               command: "mix test",
               item_id: "u1",
               category: "run",
               summary: "Run the suite"
             }
           ]

    assert Claude.items(edit, :desktop) == [
             %{
               kind: "files",
               name: "Edit",
               files: ["tip.ex"],
               count: 1,
               item_id: "u1",
               category: "edit",
               summary: "tip.ex"
             }
           ]

    assert [%{files: ["a.ipynb"], count: 1}] = Claude.items(notebook, :desktop)

    for {row, name, extra} <- [
          {bash, "Bash", []},
          {edit, "Edit", [:count]},
          {notebook, "NotebookEdit", [:count]}
        ] do
      assert [%{name: ^name} = phone] = Claude.items(row, :phone)

      assert Map.keys(phone) |> Enum.sort() ==
               Enum.sort([:category, :item_id, :kind, :name] ++ extra)
    end
  end

  defp report(task, use, status, calls) do
    usage = "<usage><subagent_tokens>9</subagent_tokens><tool_uses>#{calls}</tool_uses></usage>"

    "<task-notification>\n<task-id>#{task}</task-id>\n<tool-use-id>#{use}</tool-use-id>\n" <>
      "<status>#{status}</status>\n<summary>Agent \"Count\" finished</summary>\n" <>
      "<result><tool_uses>99</tool_uses></result>\n#{usage}\n</task-notification>"
  end

  test "a Claude helper shows where it started and again where it ended, as one subagent" do
    input = %{
      "description" => "Find the parser",
      "subagent_type" => "Explore",
      "prompt" => @secret
    }

    call = %{"type" => "tool_use", "id" => "a1", "name" => "Agent", "input" => input}

    start = %{
      "type" => "assistant",
      "timestamp" => "2026-12-18T04:29:36.955Z",
      "message" => %{"content" => [call]}
    }

    assert [first] = Claude.items(start, :desktop)
    assert %{kind: "subagent", item_id: "a1", role: "Explore", category: "subagent"} = first
    assert %{summary: "Find the parser", started_at: 1_797_568_176} = first
    refute Map.has_key?(first, :status)
    assert [phone] = Claude.items(start, :phone)
    refute Map.has_key?(phone, :summary) or inspect(phone) =~ @secret

    answer = fn result ->
      block = %{"type" => "tool_result", "tool_use_id" => "a1", "content" => "launched"}

      %{
        "type" => "user",
        "timestamp" => "2026-12-18T04:30:36.000Z",
        "toolUseResult" => result,
        "message" => %{"content" => [block]}
      }
    end

    assert [] = Claude.items(answer.(%{"status" => "async_launched", "agentId" => "a0"}), :phone)

    waited = %{
      "status" => "completed",
      "agentId" => "a0",
      "agentType" => "Explore",
      "totalToolUseCount" => 5
    }

    assert [ended] = Claude.items(answer.(waited), :phone)

    assert ended == %{
             kind: "subagent",
             item_id: "a1",
             status: "completed",
             role: "Explore",
             calls: 5,
             ended_at: 1_797_568_236
           }

    row = fn text ->
      %{
        "type" => "user",
        "timestamp" => "2026-12-18T04:31:00.000Z",
        "origin" => %{"kind" => "task-notification"},
        "message" => %{"content" => text}
      }
    end

    assert [
             %{
               kind: "subagent",
               item_id: "a1",
               status: "stopped",
               calls: 4,
               ended_at: 1_797_568_260
             }
           ] =
             Claude.items(row.(report("a0123456789abcdef", "a1", "killed", 4)), :desktop)

    queued = %{
      "type" => "attachment",
      "timestamp" => "2026-12-18T04:31:00.000Z",
      "attachment" => %{
        "type" => "queued_command",
        "origin" => %{"kind" => "task-notification"},
        "prompt" => report("a0123456789abcdef", "a1", "completed", 2)
      }
    }

    assert [%{kind: "subagent", item_id: "a1", status: "completed", calls: 2}] =
             Claude.items(queued, :phone)

    bare =
      String.replace(
        report("a0123456789abcdef", "a1", "stopped", 2),
        ~r/<usage>.*<\/usage>\n/,
        ""
      )

    assert [%{status: "stopped"} = unknown] = Claude.items(row.(bare), :phone)
    refute Map.has_key?(unknown, :calls)
    assert [] = Claude.items(row.(report("b0123456789abcdef", "a1", "completed", 2)), :phone)

    assert [] =
             Claude.items(
               row.(
                 String.replace(
                   report("a0123456789abcdef", "a1", "completed", 2),
                   "<tool-use-id>a1</tool-use-id>\n",
                   ""
                 )
               ),
               :phone
             )
  end

  test "a Codex helper's start and end share one ID and name the helper, never its thread" do
    activity = fn kind ->
      %{
        "type" => "subAgentActivity",
        "id" => "call_#{kind}",
        "kind" => kind,
        "agentThreadId" => "child-1",
        "agentPath" => "/root/count",
        "startedAtMs" => 1_797_568_449_066
      }
    end

    id = FermixCoding.Codex.helper_id("child-1")

    assert [%{kind: "subagent", item_id: ^id, role: "count", started_at: 1_797_568_449} = first] =
             Codex.items(activity.("started"), :desktop)

    refute Map.has_key?(first, :status) or inspect(first) =~ "child-1"

    assert [%{item_id: ^id, status: "completed", ended_at: 1_797_568_449}] =
             Codex.items(activity.("completed"), :phone)

    assert [%{item_id: ^id, status: "stopped"}] = Codex.items(activity.("interrupted"), :phone)
    assert [] = Codex.items(activity.("interacted"), :phone)
  end

  test "a Claude helper's history is its own transcript, and its cursor reads on only there",
       ctx do
    row = fn fields ->
      Jason.encode!(Map.merge(%{sessionId: @id, timestamp: "2026-12-18T04:29:36.955Z"}, fields)) <>
        "\n"
    end

    call = %{type: "tool_use", id: "toolu_helper", name: "Agent", input: %{description: "Count"}}

    File.write!(ctx.task.source_path, [
      row.(%{type: "user", uuid: "u1", message: %{content: "Go"}}),
      row.(%{type: "assistant", uuid: "u2", message: %{content: [call]}})
    ])

    helpers = Path.join([Path.dirname(ctx.task.source_path), @id, "subagents"])
    File.mkdir_p!(helpers)
    own = fn agent, fields -> row.(Map.merge(%{isSidechain: true, agentId: agent}, fields)) end
    other = "a0000000000000000"
    File.write!(Path.join(helpers, "agent-#{other}.meta.json"), ~s({"toolUseId":"toolu_other"}))
    said = %{type: "assistant", uuid: "o1", message: %{content: "Not this one"}}
    File.write!(Path.join(helpers, "agent-#{other}.jsonl"), own.(other, said))
    agent = "ac01fdca62921d2ad"
    meta = ~s({"agentType":"Explore","toolUseId":"toolu_helper"})
    File.write!(Path.join(helpers, "agent-#{agent}.meta.json"), meta)
    ls = %{type: "tool_use", id: "toolu_ls", name: "Bash", input: %{command: "ls"}}

    File.write!(Path.join(helpers, "agent-#{agent}.jsonl"), [
      own.(agent, %{type: "user", uuid: "s1", message: %{content: "Count the files"}}),
      own.(agent, %{type: "assistant", uuid: "s2", message: %{content: [ls]}}),
      own.(agent, %{
        type: "user",
        uuid: "s3",
        message: %{content: [%{type: "tool_result", tool_use_id: "toolu_ls", content: "a b"}]}
      }),
      own.(agent, %{type: "assistant", uuid: "s4", message: %{content: "Two files"}})
    ])

    helper = %{"subagent" => "toolu_helper"}

    assert {:ok, %{items: items, next_cursor: nil}} =
             History.page(ctx.task, :desktop, helper, ctx.opts)

    assert [
             %{kind: "user", text: "Count the files"},
             %{kind: "command", item_id: "toolu_ls", command: "ls"},
             %{kind: "tool_result", item_id: "toolu_ls", status: "completed"},
             %{kind: "reply", text: "Two files"}
           ] = items

    refute Enum.any?(items, &Map.has_key?(&1, :turn_ref))
    assert %{output_id: out} = Enum.at(items, 2)
    key = ctx.opts[:reference]
    assert {:ok, %{bytes: "a b"}} = History.output(ctx.task, key, out, ctx.opts)

    assert {:ok, %{items: [%{kind: "user", turn_ref: _}, %{kind: "subagent"}]}} =
             History.page(ctx.task, :desktop, %{}, ctx.opts)

    first = Map.put(helper, "limit", 1)

    assert {:ok, %{items: [%{kind: "reply"}], next_cursor: cursor, turns: []}} =
             History.page(ctx.task, :phone, first, ctx.opts)

    # No turn is looked for.
    assert {[_one], {:ok, _}} = reads(ctx, first)
    next = %{"subagent" => "toolu_helper", "cursor" => cursor}

    assert {:ok, %{items: before, next_cursor: nil, turns: []}} =
             History.page(ctx.task, :phone, next, ctx.opts)

    assert ["user", "command", "tool_result"] = Enum.map(before, & &1.kind)
    assert {:error, :stale_page} = History.page(ctx.task, :phone, %{"cursor" => cursor}, ctx.opts)

    assert {:error, :stale_page} =
             History.page(ctx.task, :phone, %{next | "subagent" => "toolu_other"}, ctx.opts)

    assert {:ok, %{items: [%{kind: "reply", text: "Not this one"}]}} =
             History.page(ctx.task, :phone, %{"subagent" => "toolu_other"}, ctx.opts)

    assert {:error, :history_unavailable} =
             History.page(ctx.task, :phone, %{"subagent" => "toolu_missing"}, ctx.opts)
  end

  test "a Codex helper's history is its own thread among its session's, newest turns first" do
    home = SafeRm.make_tmp_dir!("code-helper")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    child = %{"id" => "child-1", "parentThreadId" => "parent-thread"}
    elsewhere = %{"id" => "child-2", "parentThreadId" => "another"}

    said =
      &%{"type" => "userMessage", "id" => &1, "content" => [%{"type" => "text", "text" => &2}]}

    first = %{
      "id" => "turn-1",
      "items" => [
        said.("u1", "Count the files"),
        %{"type" => "agentMessage", "id" => "m1", "text" => "Counting"},
        %{"type" => "commandExecution", "id" => "c1", "command" => "ls", "status" => "completed"}
      ]
    }

    later = %{"id" => "turn-2", "items" => [said.("u2", "Now the folders")]}
    list = Jason.encode!(%{"data" => [elsewhere, child], "nextCursor" => nil})
    newest = Jason.encode!(%{"data" => [later, first], "nextCursor" => nil})
    stub = Path.join(home, "codex")

    File.write!(stub, """
    #!/bin/sh
    set -eu
    if [ "$1" = --version ]; then echo 'codex-cli 0.178.0'; exit 0; fi
    IFS= read -r initialize
    echo '{"id":1,"result":{"userAgent":"codex-cli/0.178.0"}}'
    IFS= read -r initialized
    while IFS= read -r line; do
      printf '%s\\n' "$line" >> "$HOME/requests"
      id=${line#*'"id":'}; id=${id%%[!0-9]*}
      case "$line" in
        *'"thread/list"'*)
          # Codex answers this filter only to a client that asked for its
          # experimental API.
          case "$initialize" in
            *'"experimentalApi":true'*) printf '{"id":%s,"result":%s}\\n' "$id" '#{list}' ;;
            *) printf '{"id":%s,"error":{"code":-32600,"message":"thread/list.parentThreadId requires experimentalApi capability"}}\\n' "$id" ;;
          esac
          ;;
        *'"thread/turns/list"'*) printf '{"id":%s,"result":%s}\\n' "$id" '#{newest}' ;;
        *) exit 1 ;;
      esac
    done
    """)

    File.chmod!(stub, 0o700)

    opts =
      [
        worker: start_supervised!({FermixCore.Coding.Executor.WorkerManager, name: nil}),
        home: home,
        user: "owner",
        path: "/bin:/usr/bin",
        find_executable: fn name -> if name == "codex", do: stub end,
        codex_home: Path.join(home, "codex-state"),
        system_root: home,
        reference: %{key: :crypto.strong_rand_bytes(32), aad: "one-owner"}
      ] ++ CodexReaders.start!()

    task = %{task_id: "t", native_id: "parent-thread", agent: "codex", cwd: nil}
    helper = %{"subagent" => FermixCoding.Codex.helper_id("child-1")}

    assert {:ok, %{items: items, next_cursor: nil}} =
             History.page(task, :desktop, helper, opts)

    assert [
             %{kind: "user", text: "Count the files"},
             %{kind: "reply", text: "Counting"},
             %{kind: "command", item_id: "c1"},
             %{kind: "user", text: "Now the folders"}
           ] = items

    refute Enum.any?(items, &Map.has_key?(&1, :turn_ref))
    requests = File.read!(Path.join(home, "requests")) |> String.split("\n", trim: true)
    [listed, read] = Enum.map(requests, &Jason.decode!/1)

    assert %{"method" => "thread/list", "params" => %{"parentThreadId" => "parent-thread"}} =
             listed

    assert %{"method" => "thread/turns/list", "params" => %{"threadId" => "child-1"} = params} =
             read

    assert params["sortDirection"] == "desc"

    # The newest of its items, then the ones before.
    newest = Map.put(helper, "limit", 2)

    assert {:ok, %{items: [%{item_id: "c1"}, %{text: "Now the folders"}], next_cursor: cursor}} =
             History.page(task, :desktop, newest, opts)

    assert {:ok, %{items: [%{text: "Count the files"}, %{text: "Counting"}], next_cursor: nil}} =
             History.page(task, :desktop, Map.put(helper, "cursor", cursor), opts)

    assert {:error, :history_unavailable} =
             History.page(
               task,
               :desktop,
               %{"subagent" => FermixCoding.Codex.helper_id("child-2")},
               opts
             )
  end

  test "a Claude step and its result carry the call's ID, so calls made together pair up" do
    call = &%{"type" => "tool_use", "id" => &1, "name" => &2, "input" => &3}
    result = &%{"type" => "tool_result", "tool_use_id" => &1, "is_error" => &2}
    asked = &%{"type" => "assistant", "message" => %{"content" => &1}}
    answered = &%{"type" => "user", "message" => %{"content" => &1}}
    edit = call.("call-edit", "Edit", %{"file_path" => "/project/tip.py"})
    test = call.("call-test", "Bash", %{"command" => "pytest"})

    for client <- [:phone, :desktop] do
      assert [%{kind: "files", item_id: "call-edit"}, %{kind: "command", item_id: "call-test"}] =
               Claude.items(asked.([edit, test]), client)

      assert [
               %{kind: "tool_result", item_id: "call-edit", status: "completed"},
               %{kind: "tool_result", item_id: "call-test", status: "failed"}
             ] =
               Claude.items(
                 answered.([result.("call-edit", false), result.("call-test", true)]),
                 client
               )
    end

    edge = String.duplicate("x", 128)

    for id <- [nil, "", 7, edge <> "x"], client <- [:phone, :desktop] do
      assert [step] = Claude.items(asked.([call.(id, "Bash", %{})]), client)
      assert [reply] = Claude.items(answered.([result.(id, false)]), client)
      refute Map.has_key?(step, :item_id) or Map.has_key?(reply, :item_id)
    end

    assert [%{item_id: ^edge}] = Claude.items(asked.([call.(edge, "Bash", %{})]), :phone)
    assert [%{item_id: ^edge}] = Claude.items(answered.([result.(edge, false)]), :phone)
  end

  # The keys are Claude Code's own, as 2.1.319 to 2.1.358 write them. Its kind
  # `user-rejected` covers a No and a stop alike, and a rule in the owner's own
  # settings can name the owner as the one who refused.
  test "a Claude step the owner denied is declined and one they stopped is stopped, never failed" do
    row = fn error?, said ->
      block = %{"type" => "tool_result", "tool_use_id" => "b1", "is_error" => error?}
      Map.merge(%{"type" => "user", "message" => %{"content" => [block]}}, said)
    end

    by = &%{"permissionDecision" => %{"decision" => "reject", "source" => &1}}
    owner = by.("user_reject")
    own_rule = &put_in(owner, ["permissionDecision", "reasonType"], &1)
    marked = &Map.merge(&3, %{"toolDenialKind" => &1, "toolCallEnded" => &2})
    said = &%{"toolUseResult" => "Error: Exit code 137\n" <> &1}

    cut_off =
      "This command was cut off: it was killed while Claude Code was shutting down, " <>
        "so any exit code comes from the kill, not from the command."

    for {said, status} <- [
          {marked.("permission-rule", "refused", owner), "declined"},
          {marked.("user-rejected", "refused", %{"toolDenialBeforeRun" => true}), "declined"},
          {marked.("permission-rule", nil, owner), "declined"},
          {marked.("user-rejected", nil, owner), "declined"},
          {marked.("user-rejected", nil, %{"toolDenialByPerson" => true}), "declined"},
          {marked.("user-rejected", "stopped_before_run", %{}), "stopped"},
          {marked.("user-rejected", "stopped_during_run", %{}), "stopped"},
          {marked.(nil, "task_stopped", %{}), "stopped"},
          {marked.("user-rejected", nil, %{}), "stopped"},
          {marked.("user-rejected", nil, %{"toolDenialBeforeRun" => true}), "stopped"},
          {marked.("interrupted", nil, %{}), "stopped"},
          {marked.("cancelled", nil, %{}), "stopped"},
          {marked.("permission-rule", nil, own_rule.("rule")), "failed"},
          {marked.("permission-rule", nil, own_rule.("subcommandResults")), "failed"},
          {marked.("permission-rule", nil, by.("config")), "failed"},
          {marked.("user-rejected", nil, by.("config")), "failed"},
          {marked.("automode-blocked", nil, by.("config")), "failed"},
          {marked.(nil, "target_unavailable", %{}), "failed"},
          {said.("\n\n" <> cut_off), "stopped"},
          {said.("one line of output\n\n" <> cut_off), "stopped"},
          {said.(cut_off <> "\n1 test failed"), "failed"},
          {said.("killed"), "failed"},
          {marked.(7, 7, %{"permissionDecision" => "no"}), "failed"},
          {%{}, "failed"}
        ],
        client <- [:phone, :desktop] do
      assert [%{kind: "tool_result", item_id: "b1", status: ^status}] =
               Claude.items(row.(true, said), client)
    end

    ran = %{"permissionDecision" => %{"decision" => "accept", "source" => "user_temporary"}}
    assert [%{status: "completed"}] = Claude.items(row.(false, ran), :phone)

    # A Codex message answers no Claude call.
    %{"message" => %{"content" => blocks}} = row.(true, %{})
    assert [] = Codex.items(%{"type" => "userMessage", "content" => blocks}, :desktop)
  end

  # Whole lines, shaped as a terminal's Claude Code records them. A step that a
  # hook refused is `failed` in the contract, whoever answered through the hook.
  test "what history says of each step that a terminal's record says did not run" do
    fixture = "../../../../fermix_coding/test/fixtures/claude_record_calls.jsonl"
    rows = fixture |> Path.expand(__DIR__) |> File.stream!() |> Enum.map(&Jason.decode!/1)

    for client <- [:phone, :desktop] do
      said =
        for %{"type" => "user"} = row <- rows,
            %{kind: "tool_result", item_id: id, status: status} <- Claude.items(row, client),
            status != "completed",
            into: %{},
            do: {id, status}

      assert said == %{
               "toolu_01DeniedByHook0000000000" => "failed",
               "toolu_01QuestionDenied00000001" => "failed",
               "toolu_01PlanDenied000000000001" => "failed",
               "toolu_01DeclinedInTerminal0001" => "declined",
               "toolu_01StoppedBeforeRun000001" => "stopped",
               "toolu_01StoppedDuringRun000001" => "stopped",
               "toolu_01RefusedInFermix0000001" => "declined",
               "toolu_01OnlyBeforeRun000000000" => "stopped",
               "toolu_01DeclinedInOlderRecord1" => "declined"
             }
    end
  end

  test "a step says what it did: its words for the desktop, its category for every app" do
    use = fn name, input ->
      call = %{"type" => "tool_use", "id" => "c1", "name" => name, "input" => input}
      %{"type" => "assistant", "message" => %{"content" => [call]}}
    end

    place = %{dir: "/project"}
    bash = use.("Bash", %{"command" => "pytest -q", "description" => "Run the tests"})

    assert [%{kind: "command", category: "run", summary: "Run the tests"}] =
             Claude.items(bash, :desktop, place)

    for {client, step} <- [phone: Claude.items(bash, :phone, place)] do
      assert [%{category: "run"} = shown] = step, "#{client}"
      refute Map.has_key?(shown, :summary)
    end

    read = use.("Read", %{"file_path" => "/project/src/tip.py"})
    assert [%{category: "read", summary: "src/tip.py"}] = Claude.items(read, :desktop, place)
    mcp = use.("mcp__github__list_pulls", %{"state" => "open"})

    for client <- [:phone, :desktop] do
      assert [%{category: "mcp", server: "github"}] = Claude.items(mcp, client, place)
    end

    pulls = %{"type" => "mcpToolCall", "server" => "github", "tool" => "list_pulls"}

    assert [%{kind: "tool", category: "mcp", server: "github", summary: "list_pulls"}] =
             Codex.items(Map.put(pulls, "status", "completed"), :desktop, place)

    change = %{"type" => "fileChange", "changes" => [%{"path" => "/project/src/tip.py"}]}

    assert [%{kind: "files", category: "edit", summary: "src/tip.py"}] =
             Codex.items(change, :desktop, place)

    refute inspect(Codex.items(change, :phone, place)) =~ "tip.py"
  end

  test "Claude's todo list shows as the turn's checklist right after its call, on every app" do
    todos = [
      %{"content" => "Fix rounding", "status" => "completed"},
      %{"content" => "Run the tests", "status" => "pending"}
    ]

    use = %{
      "type" => "tool_use",
      "id" => "t1",
      "name" => "TodoWrite",
      "input" => %{"todos" => todos}
    }

    row = %{"type" => "assistant", "message" => %{"content" => [use]}}

    for client <- [:phone, :desktop] do
      assert [
               %{kind: "tool", item_id: "t1", category: "plan"},
               %{
                 kind: "checklist",
                 item_id: "checklist",
                 count: 2,
                 steps: [
                   %{"text" => "Fix rounding", "state" => "completed"},
                   %{"text" => "Run the tests", "state" => "pending"}
                 ]
               }
             ] = Claude.items(row, client)
    end
  end

  test "Claude's interrupt lines are not the owner's messages, and other bracketed text is" do
    said = fn content ->
      %{"type" => "user", "message" => %{"role" => "user", "content" => content}}
    end

    block = fn text -> %{"type" => "text", "text" => text} end

    for marker <- ["[Request interrupted by user]", "[Request interrupted by user for tool use]"],
        row <- [said.(marker), said.([block.(marker)])],
        client <- [:phone, :desktop] do
      assert Claude.items(row, client) == []
    end

    kept = said.([block.("[Request interrupted by user] and then go on")])

    assert [%{kind: "user", text: "[Request interrupted by user] and then go on"}] =
             Claude.items(kept, :phone)

    assert [%{kind: "user", text: "[draft]"}] = Claude.items(said.("[draft]"), :desktop)
  end

  test "Claude items keep opaque turn attribution across pages and changing speakers", ctx do
    rows = [
      %{type: "user", uuid: "user-1", message: %{content: "Question"}},
      %{type: "assistant", uuid: "reply-1", parentUuid: "user-1", message: %{content: "Answer"}},
      %{type: "user", uuid: "user-2", parentUuid: "reply-1", message: %{content: "Follow-up"}},
      %{type: "assistant", uuid: "reply-2", parentUuid: "user-2", message: %{content: "Sure"}}
    ]

    body =
      Enum.map_join(rows, "", fn row -> Jason.encode!(Map.put(row, :sessionId, @id)) <> "\n" end)

    File.write!(ctx.task.source_path, body)
    opts = ctx.opts

    # The reply names its turn before the page with the turn's message is read.
    assert {:ok, %{items: [%{text: "Sure", turn_ref: next}], next_cursor: cursor}} =
             History.page(ctx.task, :phone, %{"limit" => 1}, opts)

    assert {:ok, %{items: older, next_cursor: nil}} =
             History.page(ctx.task, :phone, %{"cursor" => cursor}, opts)

    assert [%{turn_ref: key}, %{turn_ref: key}, %{text: "Follow-up", turn_ref: ^next}] = older

    refute key == next
    refute inspect([key, next]) =~ "user-"
    refute Base.url_decode64!(cursor, padding: false) =~ "user-1"
  end

  test "a reply Claude Code wrote itself is not the model's, and an API error still warns", ctx do
    said = fn model, extra ->
      message = %{model: model, content: [%{type: "text", text: "No response requested."}]}
      Map.merge(%{type: "assistant", message: message}, extra)
    end

    rows = [
      %{type: "user", uuid: "user-1", message: %{content: "Question"}},
      said.("claude-test", %{uuid: "reply-1"}),
      %{type: "user", uuid: "stop", message: %{content: "[Request interrupted by user]"}},
      said.("<synthetic>", %{uuid: "own-1"})
    ]

    line = &(Jason.encode!(Map.merge(&1, %{sessionId: @id, cwd: ctx.root})) <> "\n")
    File.write!(ctx.task.source_path, Enum.map_join(rows, "", line))
    assert {:ok, %{model: "claude-test"}} = ClaudeTranscript.header(ctx.task.source_path)
    decoded = &Jason.decode!(Jason.encode!(&1))

    for client <- [:phone, :desktop] do
      assert {:ok, %{items: [%{kind: "user"}, %{kind: "reply"}]}} =
               History.page(ctx.task, client, %{}, ctx.opts)

      assert Claude.items(decoded.(said.("<synthetic>", %{})), client) == []
      failed = decoded.(said.("<synthetic>", %{isApiErrorMessage: true}))
      assert [%{kind: "warning", status: "failed"}] = Claude.items(failed, client)
      assert [%{kind: "reply"}] = Claude.items(decoded.(said.("synthetic", %{})), client)
    end
  end

  test "a compaction's summary is not the owner's: the compaction shows once and the turn goes on",
       ctx do
    summary =
      "This session is being continued from a previous conversation that ran out of context."

    rows = [
      %{type: "user", uuid: "user-1", message: %{content: "Question"}},
      %{type: "assistant", uuid: "reply-1", message: %{content: "Working"}},
      %{type: "system", subtype: "compact_boundary", uuid: "boundary-1"},
      %{
        type: "user",
        uuid: "summary-1",
        isCompactSummary: true,
        isVisibleInTranscriptOnly: true,
        message: %{content: summary}
      },
      %{type: "assistant", uuid: "reply-2", message: %{content: "Answer"}}
    ]

    line = &(Jason.encode!(Map.merge(&1, %{sessionId: @id, cwd: ctx.root})) <> "\n")
    File.write!(ctx.task.source_path, Enum.map_join(rows, "", line))

    for client <- [:phone, :desktop] do
      assert {:ok, %{items: [asked, working, %{kind: "compaction"}, answer]}} =
               History.page(ctx.task, client, %{}, ctx.opts)

      assert %{kind: "user", text: "Question"} = asked
      assert asked.turn_ref == working.turn_ref and working.turn_ref == answer.turn_ref
    end

    assert {:ok, %{native_turn: "user-1"}} = ClaudeTranscript.header(ctx.task.source_path)

    refute ClaudeTranscript.prompt?(%{
             "type" => "user",
             "isCompactSummary" => true,
             "message" => %{"content" => summary}
           })
  end

  # What Claude Code writes at its own command, typed in a terminal or sent by Fermix: the
  # boundary, and then four rows in the owner's voice.
  test "a compaction that was asked for shows once, in the turn before it, and its command never",
       ctx do
    line = &row(&1, Map.merge(%{sessionId: @id, cwd: ctx.root}, &2))
    user = &line.(&1, Map.merge(%{type: "user", message: %{content: &2}}, &3))
    boundary = %{type: "system", subtype: "compact_boundary"}
    command = "<command-name>/compact</command-name>\n<command-args>Keep it</command-args>"

    asked = [
      line.("b1", Map.put(boundary, :compact_metadata, %{trigger: "manual"})),
      user.("s1", "The session so far: twelve crates.", %{isCompactSummary: true}),
      user.("m1", "<local-command-caveat>Not for it</local-command-caveat>", %{isMeta: true}),
      user.("c1", command, %{}),
      user.("o1", "<local-command-stdout>Compacted</local-command-stdout>", %{})
    ]

    path = ctx.task.source_path
    first = [user.("u1", "Count the crates", %{}), line.("a1", assistant_body("Twelve"))]
    File.write!(path, first)
    {:ok, at, _, _} = History.anchor(ctx.task, :phone, ctx.opts)
    File.write!(path, asked, [:append])
    assert {:ok, [%{kind: "compaction"}], _next} = History.since(ctx.task, :phone, at, ctx.opts)
    assert {:ok, %{native_turn: "u1"}} = ClaudeTranscript.header(path)

    File.write!(path, [user.("u2", "And the baskets", %{}), line.("a2", assistant_body("Six"))], [
      :append
    ])

    for client <- [:phone, :desktop] do
      assert {:ok, %{items: items, turns: turns}} = History.page(ctx.task, client, %{}, ctx.opts)
      assert Enum.map(items, & &1.kind) == ~w(user reply compaction user reply)
      assert [one, one, one, two, two] = Enum.map(items, & &1.turn_ref)
      assert Enum.map(turns, & &1.turn_ref) == [one, two]
    end

    # A page that ends at any of those rows is followed as it would be without them.
    for limit <- 1..3 do
      shown = ctx |> pages(%{"limit" => limit}) |> Enum.concat() |> Enum.map(& &1.kind)
      assert shown == ~w(user reply compaction user reply), "limit #{limit}"
    end
  end

  test "a prompt that shows its pictures before its words opens its own turn", ctx do
    picture = %{type: "image", source: %{type: "base64", media_type: "image/png", data: "AAAA"}}
    words = %{type: "text", text: "This one"}

    rows = [
      %{type: "user", uuid: "user-1", message: %{content: "Question"}},
      %{type: "assistant", uuid: "reply-1", message: %{content: "Answer"}},
      %{type: "user", uuid: "user-2", message: %{content: [picture, words]}},
      %{type: "assistant", uuid: "reply-2", message: %{content: "Seen"}}
    ]

    line = &(Jason.encode!(Map.merge(&1, %{sessionId: @id, cwd: ctx.root})) <> "\n")
    File.write!(ctx.task.source_path, Enum.map_join(rows, "", line))

    assert {:ok, %{items: [asked, answer, shown, seen]}} =
             History.page(ctx.task, :desktop, %{}, ctx.opts)

    assert %{kind: "user", text: "This one"} = shown
    assert asked.turn_ref == answer.turn_ref
    assert shown.turn_ref == seen.turn_ref and shown.turn_ref != answer.turn_ref
    assert {:ok, %{native_turn: "user-2"}} = ClaudeTranscript.header(ctx.task.source_path)

    only = %{"type" => "user", "message" => %{"content" => [%{"type" => "image"}]}}
    refute ClaudeTranscript.prompt?(only)
    reply = %{"type" => "tool_result", "tool_use_id" => "call"}

    refute ClaudeTranscript.prompt?(
             put_in(only, ["message", "content"], [%{"type" => "image"}, reply])
           )
  end

  test "a helper's report is not the owner's, and Claude's answer to it stays in the owner's turn",
       ctx do
    agent = %{type: "tool_use", id: "use-h1", name: "Agent", input: %{description: "Count"}}
    launched = %{type: "tool_result", tool_use_id: "use-h1", content: "Async agent launched"}

    report =
      "<task-notification>\n<task-id>h1</task-id>\n<status>completed</status>\n</task-notification>"

    rows = [
      %{type: "user", uuid: "user-1", message: %{content: "Count the files"}},
      %{type: "assistant", uuid: "call-1", message: %{content: [agent]}},
      %{type: "user", uuid: "launch-1", message: %{content: [launched]}},
      %{type: "assistant", uuid: "reply-1", message: %{content: "It is counting."}},
      %{
        type: "user",
        uuid: "report-1",
        origin: %{kind: "task-notification", producer: "session-task"},
        message: %{content: report}
      },
      %{type: "assistant", uuid: "reply-2", message: %{content: "Two files."}}
    ]

    line = &(Jason.encode!(Map.merge(&1, %{sessionId: @id, cwd: ctx.root})) <> "\n")
    File.write!(ctx.task.source_path, Enum.map_join(rows, "", line))

    assert {:ok, %{items: items}} = History.page(ctx.task, :desktop, %{}, ctx.opts)
    assert [%{kind: "user", text: "Count the files"} | _] = items
    assert [%{text: "Two files."} | _] = Enum.reverse(items)
    assert Enum.count(items, &(&1.kind == "user")) == 1
    assert items |> Enum.map(& &1.turn_ref) |> Enum.uniq() |> length() == 1
    refute inspect(items) =~ "task-notification"
    assert {:ok, %{native_turn: "user-1"}} = ClaudeTranscript.header(ctx.task.source_path)
  end

  test "the owner's message shows its files as chips, never the block or path Fermix added",
       ctx do
    copies = Path.join(ctx.root, "materialized")

    sent =
      "Say what app it shows\n\nAttached files:\n- notes.txt: #{copies}/t1/notes.txt\n- File 2: #{copies}/t1/File"

    typed =
      "Keep this\n\nAttached files:\n- notes.txt: #{copies}/t1/notes.txt\n- plan: /elsewhere/plan.md"

    picture = %{type: "image", source: %{type: "base64", media_type: "image/png", data: "AAAA"}}

    rows = [
      %{
        type: "user",
        uuid: "user-1",
        message: %{content: [picture, %{type: "text", text: sent}]}
      },
      %{type: "assistant", uuid: "reply-1", message: %{content: "Seen"}},
      %{type: "user", uuid: "user-2", message: %{content: typed}},
      %{type: "user", uuid: "user-3", message: %{content: [picture, picture]}}
    ]

    line = &(Jason.encode!(Map.merge(&1, %{sessionId: @id, cwd: ctx.root})) <> "\n")
    File.write!(ctx.task.source_path, Enum.map_join(rows, "", line))
    opts = Keyword.put(ctx.opts, :copies, copies)

    assert {:ok, %{items: [asked, _seen, kept, shown]}} =
             History.page(ctx.task, :phone, %{}, opts)

    assert %{kind: "user", text: "Say what app it shows"} = asked

    assert asked.attachments == [
             %{kind: "picture"},
             %{kind: "file", name: "notes.txt"},
             %{kind: "file", name: "File 2"}
           ]

    assert %{kind: "user", text: ^typed} = kept
    refute Map.has_key?(kept, :attachments)

    assert %{kind: "user", text: "", attachments: [%{kind: "picture"}, %{kind: "picture"}]} =
             shown

    refute inspect([asked, shown]) =~ copies

    assert {:ok, %{items: [%{text: ^sent} = plain | _]}} =
             History.page(ctx.task, :phone, %{}, ctx.opts)

    assert plain.attachments == [%{kind: "picture"}]

    # Fermix names each copy in a folder of its turn's own, directly in the
    # copies folder: a path of any other shape is the owner's own words.
    for stray <- ["#{copies}/notes.txt", "#{copies}/t1/deeper/notes.txt", "#{copies}/t1/"] do
      words = "Keep this\n\nAttached files:\n- notes.txt: " <> stray
      assert AttachedFiles.detach(words, copies) == {words, []}
    end
  end

  test "every item a Claude history page sends holds to the item schema", ctx do
    schema =
      Path.expand("../../../priv/companion/coding.schema.json", __DIR__)
      |> File.read!()
      |> Jason.decode!()

    use = fn id, name, input -> %{type: "tool_use", id: id, name: name, input: input} end
    result = %{type: "tool_result", tool_use_id: "call-1", content: "ok"}

    rows = [
      %{type: "user", uuid: "user-1", message: %{content: "Check the totals"}},
      %{
        type: "assistant",
        uuid: "reply-1",
        message: %{
          content: [
            %{type: "text", text: "Looking."},
            use.("call-1", "Bash", %{command: "make totals", description: "Run totals"}),
            use.("call-2", "Edit", %{file_path: Path.join(ctx.root, "a.txt")}),
            use.("call-3", "WebSearch", %{query: "ledger"}),
            use.("call-4", "Task", %{description: "Check", subagent_type: "general-purpose"})
          ]
        }
      },
      %{type: "user", uuid: "user-2", message: %{content: [result]}},
      %{type: "assistant", uuid: "reply-2", message: %{content: "Done."}},
      %{
        type: "assistant",
        uuid: "error-1",
        error: "rate_limit",
        isApiErrorMessage: true,
        message: %{model: "<synthetic>", content: [%{type: "text", text: "Rate limited"}]}
      }
    ]

    line = &(Jason.encode!(Map.merge(&1, %{sessionId: @id, cwd: ctx.root})) <> "\n")
    File.write!(ctx.task.source_path, Enum.map_join(rows, "", line) <> "{broken\n")

    for audience <- [:phone, :desktop] do
      assert {:ok, %{items: items}} = History.page(ctx.task, audience, %{}, ctx.opts)
      kinds = items |> Enum.map(& &1.kind) |> Enum.uniq()
      assert ~w(user reply command files tool subagent tool_result gap warning) -- kinds == []

      for item <- items do
        wire = item |> Jason.encode!() |> Jason.decode!()
        ref = FermixTestSupport.WireSchema.ref("coding_item")
        assert FermixTestSupport.WireSchema.errors(wire, ref, schema) == [], inspect(item)
      end
    end
  end

  # The golden history reply is the page History gives for this transcript,
  # so the example an app builds its decoder from is the engine's own.
  test "the golden history reply is the page History gives for its transcript", ctx do
    golden =
      Path.expand("../../../priv/companion/fixtures/coding_replies.jsonl", __DIR__)
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)
      |> Enum.find(&(&1["request_id"] == "r3"))

    task = %{ctx.task | task_id: golden["result"]["task_id"]}
    use = fn id, name, input -> %{type: "tool_use", id: id, name: name, input: input} end
    at = &"2026-12-18T09:0#{&1}:00Z"
    picture = %{type: "image", source: %{type: "base64", media_type: "image/png", data: "AAAA"}}

    # The copy's path is as long as the golden's transcript had it, which
    # keeps the gap's place and so its ID.
    asked = "Match the totals to the ledger\n\nAttached files:\n- ledger.csv: /copies/t/l.cs"

    todos = [
      %{content: "Read the ledger", status: "completed"},
      %{content: "Fix the totals", status: "in_progress"}
    ]

    rows = [
      %{type: "user", uuid: "u-1", message: %{content: [picture, %{type: "text", text: asked}]}},
      %{
        type: "assistant",
        uuid: "a-1",
        message: %{content: [%{type: "text", text: "Reading the ledger first."}]}
      },
      %{
        type: "assistant",
        uuid: "a-2",
        message: %{
          content: [
            use.("call_03", "Bash", %{
              command: "python3 totals.py",
              description: "Run the totals script"
            })
          ]
        }
      },
      %{
        type: "user",
        uuid: "u-2",
        message: %{content: [%{type: "tool_result", tool_use_id: "call_03", is_error: false}]}
      },
      %{
        type: "assistant",
        uuid: "a-3",
        message: %{content: [use.("call_04", "Edit", %{file_path: "/project/totals.py"})]}
      },
      %{
        type: "assistant",
        uuid: "a-4",
        message: %{content: [use.("call_05", "WebSearch", %{query: "ledger rounding rules"})]}
      },
      %{
        type: "assistant",
        uuid: "a-5",
        timestamp: at.(1),
        message: %{
          content: [
            use.("call_06", "Agent", %{description: "Check the totals", subagent_type: "auditor"})
          ]
        }
      },
      %{
        type: "user",
        uuid: "u-3",
        timestamp: at.(2),
        toolUseResult: %{
          agentId: "a1b2",
          agentType: "auditor",
          status: "completed",
          totalToolUseCount: 4
        },
        message: %{content: [%{type: "tool_result", tool_use_id: "call_06", is_error: false}]}
      },
      %{
        type: "assistant",
        uuid: "a-6",
        message: %{content: [use.("call_07", "TodoWrite", %{todos: todos})]}
      },
      %{type: "system", subtype: "compact_boundary", uuid: "s-1"},
      %{
        type: "assistant",
        uuid: "a-7",
        error: "authentication_failed",
        isApiErrorMessage: true,
        message: %{
          model: "<synthetic>",
          content: [
            %{
              type: "text",
              text: "Failed to authenticate: OAuth session expired and could not be refreshed"
            }
          ]
        }
      }
    ]

    # Claude Code names the model on each of its rows.
    written_by = fn
      %{type: "assistant", message: message} = row ->
        %{row | message: Map.put_new(message, :model, "meadow-4-9")}

      row ->
        row
    end

    # A second turn: the owner denies a command and a helper, then stops the
    # command that runs.
    asks = fn row, call -> %{type: "assistant", uuid: row, message: %{content: [call]}} end

    ends = fn row, id, said ->
      block = %{type: "tool_result", tool_use_id: id, is_error: true}
      Map.merge(%{type: "user", uuid: row, message: %{content: [block]}}, said)
    end

    denied = %{
      toolDenialKind: "permission-rule",
      toolCallEnded: "refused",
      permissionDecision: %{decision: "reject", source: "user_reject"}
    }

    second = [
      %{type: "user", uuid: "u-7", message: %{content: "Push it, then build it all"}},
      asks.("a-8", use.("call_08", "Bash", %{command: "git push", description: "Push the fix"})),
      ends.("u-4", "call_08", denied),
      "a-9"
      |> asks.(use.("call_09", "Agent", %{description: "Recheck", subagent_type: "auditor"}))
      |> Map.put(:timestamp, at.(3)),
      ends.("u-5", "call_09", denied),
      asks.("a-10", use.("call_10", "Bash", %{command: "make all", description: "Build it all"})),
      ends.("u-6", "call_10", %{
        toolDenialKind: "user-rejected",
        toolCallEnded: "stopped_during_run"
      })
    ]

    line = &(Jason.encode!(Map.merge(&1, %{sessionId: @id, cwd: "/project"})) <> "\n")
    lines = &Enum.map_join(&1, "", fn row -> line.(written_by.(row)) end)
    File.write!(task.source_path, lines.(rows) <> "{broken\n" <> lines.(second))
    opts = Keyword.put(ctx.opts, :copies, "/copies")
    assert {:ok, %{items: items, turns: turns}} = History.page(task, :desktop, %{}, opts)
    assert golden["result"]["items"] == items |> Jason.encode!() |> Jason.decode!()

    # Two turns a terminal ran, which this computer has no record of.
    store = CodingStore.start!()
    catalog = &MachineStore.operation({:catalog, &1}, server: store)
    assert {:ok, 0} = catalog.({:model_labels, "claude", %{"meadow-4-9" => "Meadow 4.9"}})
    assert {:ok, named} = catalog.({:turns, task, turns})
    assert golden["result"]["turns"] == named |> Jason.encode!() |> Jason.decode!()
  end

  # The rows Claude Code writes for a command it runs itself, one its shell
  # runs, and one Claude answers, between turns of the owner's.
  test "a command is the owner's message, and a turn only when Claude answers it", ctx do
    user = &row(&1, %{type: "user", message: %{content: &2}})
    tag = &"<#{&1}>#{&2}</#{&1}>"

    ask = fn id, name, args ->
      parts = [{"command-name", name}, {"command-message", "x"}, {"command-args", args}]
      user.(id, Enum.map_join(parts, "\n   ", fn {part, text} -> tag.(part, text) end))
    end

    File.write!(ctx.task.source_path, [
      user.("u1", "Count the crates"),
      row("a1", assistant_body("Twelve")),
      ask.("c1", "/shelf", " "),
      user.("o1", tag.("local-command-stdout", "Shelf set")),
      user.("u2", "And the baskets"),
      row("a2", assistant_body("Six")),
      user.("b1", tag.("bash-input", "ls")),
      user.("b2", tag.("bash-stdout", "crates") <> tag.("bash-stderr", "")),
      ask.("c2", "/orchard", "north side"),
      row("a3", assistant_body("Two rows"))
    ])

    assert {:ok, %{items: items, turns: turns}} = History.page(ctx.task, :phone, %{}, ctx.opts)

    assert Enum.map(items, & &1.text) ==
             ["Count the crates", "Twelve", "/shelf", "And the baskets", "Six", "! ls"] ++
               ["/orchard north side", "Two rows"]

    [first, first, nil, second, second, nil, third, third] = Enum.map(items, & &1[:turn_ref])
    assert Enum.map(turns, & &1.turn_ref) == [first, second, third]
    refute Enum.any?(items, &(is_map_key(&1, :turn_ref) and is_nil(&1.turn_ref)))

    # Whatever row a page ends at, the cursor says whether an answer follows.
    for limit <- 1..4,
        do: assert(ctx |> pages(%{"limit" => limit}) |> Enum.concat() == items, "limit #{limit}")
  end

  # What Claude Code 2.1.358 keeps of a command it ran itself: the command, and what it printed
  # in a row of its own.
  test "what a command printed is a reply beside it, in no turn and of no model", ctx do
    user = &row(&1, %{type: "user", cwd: ctx.root, message: %{content: &2}})
    path = ctx.task.source_path

    printed =
      row("p1", %{
        type: "system",
        subtype: "local_command",
        level: "info",
        isMeta: false,
        content: "<local-command-stdout>Shelf set to: blue</local-command-stdout>"
      })

    first = [user.("u1", "Count the crates"), row("a1", model_body("meadow-4-9", "Twelve"))]
    File.write!(path, first)
    {:ok, at, _, _} = History.anchor(ctx.task, :phone, ctx.opts)
    File.write!(path, [user.("c1", "<command-name>/shelf</command-name>"), printed], [:append])
    assert {:ok, [asked, told], _next} = History.since(ctx.task, :phone, at, ctx.opts)
    assert %{kind: "user", text: "/shelf"} = asked
    assert %{kind: "reply", text: "Shelf set to: blue", item_id: id} = told
    for item <- [asked, told], do: refute(is_map_key(item, :turn_ref))

    # The session's newest turn and the model that answered it are as they were.
    assert {:ok, %{native_turn: "u1", model: "meadow-4-9", turn_model: "meadow-4-9"}} =
             ClaudeTranscript.header(path)

    File.write!(path, [user.("u2", "And the baskets"), row("a2", assistant_body("Six"))], [
      :append
    ])

    assert {:ok, %{items: items, turns: turns}} = History.page(ctx.task, :phone, %{}, ctx.opts)
    assert Enum.map(items, & &1.kind) == ~w(user reply user reply user reply)
    assert %{item_id: ^id} = Enum.at(items, 3)
    assert [one, one, nil, nil, two, two] = Enum.map(items, & &1[:turn_ref])
    assert Enum.map(turns, & &1.turn_ref) == [one, two]

    for limit <- 1..4,
        do: assert(ctx |> pages(%{"limit" => limit}) |> Enum.concat() == items, "limit #{limit}")
  end

  defp model_body(model, text), do: put_in(assistant_body(text), [:message, :model], model)

  # The app follows a session its owner uses in a terminal: a command shows as
  # it is run, outside any turn, and again as the message of its turn once
  # Claude answers it, whether a tail read it or the page did.
  test "a command a tail read or started after joins its turn as Claude answers it", ctx do
    path = ctx.task.source_path
    ask = row("c1", %{type: "user", message: %{content: "<command-name>/orchard</command-name>"}})
    answer = row("a2", assistant_body("Two rows"))
    File.write!(path, row("u1", %{type: "user", message: %{content: "Count the crates"}}))
    {:ok, at, _, _} = History.anchor(ctx.task, :phone, ctx.opts)

    File.write!(path, ask, [:append])
    assert {:ok, [waiting], next} = History.since(ctx.task, :phone, at, ctx.opts)
    assert %{kind: "user", text: "/orchard", item_id: id} = waiting
    refute Map.has_key?(waiting, :turn_ref)
    {:ok, started_after, _, read} = History.anchor(ctx.task, :phone, ctx.opts)

    File.write!(path, answer, [:append])

    for from <- [next, started_after] do
      assert {:ok, [asked, reply], {_, %{turn: turn, asked: nil}}} =
               History.since(ctx.task, :phone, from, ctx.opts)

      assert %{item_id: ^id, turn_ref: ^turn} = asked
      assert %{text: "Two rows", turn_ref: ^turn} = reply
    end

    # The page after that anchor holds the answer, in the command's turn too.
    assert {:ok, %{items: [_, %{turn_ref: turn}, %{turn_ref: turn}]}} =
             History.page(ctx.task, :phone, %{}, Keyword.put(ctx.opts, :read, read))

    assert {:ok, %{items: [%{text: "Two rows", turn_ref: ^turn}]}} =
             History.page(ctx.task, :phone, %{"limit" => 1}, Keyword.put(ctx.opts, :read, read))

    # So does a page that has no read left for so long a command.
    args = "<command-args>" <> String.duplicate("a", 2_100_000) <> "</command-args>"
    named = "<command-name>/orchard</command-name>" <> args
    long = row("c1", %{type: "user", message: %{content: named}})
    File.write!(path, [row("u1", %{type: "user", message: %{content: "Count"}}), long])
    {:ok, _, _, read} = History.anchor(ctx.task, :phone, ctx.opts)
    File.write!(path, answer, [:append])

    assert {:ok, %{items: [%{text: "Two rows", turn_ref: ^turn}], next_cursor: cursor}} =
             History.page(ctx.task, :phone, %{}, Keyword.put(ctx.opts, :read, read))

    assert {:ok, %{items: [%{text: "/orchard " <> _, turn_ref: ^turn}]}} =
             History.page(ctx.task, :phone, %{"cursor" => cursor}, ctx.opts)

    # A local command's own output or the next message answers nothing.
    File.write!(
      path,
      row("c2", %{type: "user", message: %{content: "<bash-input>ls</bash-input>"}})
    )

    {:ok, at, _, _} = History.anchor(ctx.task, :phone, ctx.opts)

    File.write!(path, [row("u3", %{type: "user", message: %{content: "Go on"}}), answer], [
      :append
    ])

    assert {:ok, [%{text: "Go on", turn_ref: turn}, %{turn_ref: turn}], _} =
             History.since(ctx.task, :phone, at, ctx.opts)
  end

  # Each page's items in the order they ran, each page before the one read
  # before it: the whole session, whatever the pages' size. Records that give
  # several items, long ones, a broken one and rows that give none among them.
  # The long session is past what one read takes; each page asks the system
  # for every folder above the file, so the smallest pages are of a short one.
  test "pages read back from the newest item give each item once, in its place and its turn",
       ctx do
    for {turns, limits} <- [{8, [1, 2, 3]}, {60, [7, 50]}], do: read_back(ctx, turns, limits)
  end

  defp read_back(ctx, turns, limits) do
    broken = div(turns, 2)
    File.write!(ctx.task.source_path, transcript(turns, broken))
    whole = ctx |> pages(%{}) |> Enum.concat()
    keys = Enum.map(whole, &{&1.kind, &1.item_id})
    assert length(keys) > 7 * turns and keys == Enum.uniq(keys)
    said = for %{text: "prompt " <> n, turn_ref: turn} <- whole, do: {String.to_integer(n), turn}
    assert Enum.map(said, &elem(&1, 0)) == Enum.to_list(1..turns)
    assert said |> Enum.uniq_by(&elem(&1, 1)) |> length() == turns

    for limit <- limits do
      pages = pages(ctx, %{"limit" => limit})
      assert unsealed(Enum.concat(pages)) == unsealed(whole), "limit #{limit}"
      assert Enum.all?(pages, &(length(&1) <= limit))
    end

    # The first turn's name, wherever its items are read.
    refs = for %{text: text, turn_ref: turn} <- whole, String.ends_with?(text, "of 1."), do: turn
    assert Enum.uniq(refs) == [elem(hd(said), 1)] and length(refs) == 3
    # After the broken line no item has a turn, until the next prompt.
    after_gap = whole |> Enum.drop_while(&(&1.kind != "gap")) |> Enum.take(3)
    prompt = "prompt #{broken + 1}"
    assert [%{kind: "gap"}, lost, %{text: ^prompt, turn_ref: _}] = after_gap
    refute Map.has_key?(lost, :turn_ref)
  end

  # An output's handle is sealed anew on every read.
  defp unsealed(items), do: Enum.map(items, &Map.replace(&1, :output_id, "sealed"))

  defp transcript(turns, broken \\ nil), do: Enum.map_join(1..turns, "", &turn_rows(&1, broken))

  defp turn_rows(n, broken) do
    call = %{type: "tool_use", id: "call-#{n}", name: "Bash", input: %{command: "ls #{n}"}}
    result = %{type: "tool_result", tool_use_id: "result-#{n}", content: "#{n}"}
    long = String.duplicate("x", rem(n * 7_919, 40_000))
    texts = for part <- 1..3, do: %{type: "text", text: "part #{part} of #{n}."}

    [
      row("u#{n}", %{type: "user", message: %{content: "prompt #{n}"}}),
      row("s#{n}", %{type: "system", subtype: "turn_duration", padding: long}),
      row("a#{n}", %{type: "assistant", message: %{content: texts}}),
      row("c#{n}", %{type: "assistant", message: %{content: [call]}}),
      row("r#{n}", %{type: "user", message: %{content: [result]}}),
      if(n == broken, do: ~s({"type":"assistant"\n), else: ""),
      row("d#{n}", assistant_body("done " <> long))
    ]
    |> Enum.join()
  end

  # One search finds a long turn's message; the pages after it take what the
  # cursor holds, and read only what fills them.
  test "a page costs the same in a short session and a long one, and a long turn is searched once",
       ctx do
    step = fn n -> row("a#{n}", assistant_body("step #{n} " <> String.duplicate("s", 900))) end
    prompt = row("u1", %{type: "user", message: %{content: "Go on"}})
    File.write!(ctx.task.source_path, [prompt, Enum.map(1..6_000, step)])
    size = File.stat!(ctx.task.source_path).size
    assert size > 5_000_000

    {lengths, {:ok, first}} = reads(ctx, %{})
    assert %{items: [%{turn_ref: turn} | _], next_cursor: cursor} = first
    assert Enum.sum(lengths) in size..(size + 1_048_576)

    {lengths, {:ok, second}} = reads(ctx, %{"cursor" => cursor})
    assert lengths == [524_288]
    assert Enum.all?(second.items, &(&1.turn_ref == turn))

    # A turn whose message is on the page is looked for nowhere.
    File.write!(ctx.task.source_path, row("u2", %{type: "user", message: %{content: "Next"}}), [
      :append
    ])

    assert {[524_288], {:ok, %{items: items}}} = reads(ctx, %{"limit" => 1})
    assert [%{text: "Next"}] = items
  end

  test "a page names the turns its items ran in, each with the model of its last reply on it",
       ctx do
    said = fn uuid, model, text ->
      row(uuid, %{type: "assistant", message: %{model: model, content: text}})
    end

    prompt = &row(&1, %{type: "user", message: %{content: &2}})

    File.write!(ctx.task.source_path, [
      prompt.("u1", "First"),
      said.("a1", "meadow-4-9", "One"),
      said.("a2", "meadow-5-2", "Two"),
      said.("a3", "<synthetic>", "Three"),
      prompt.("u2", "Second"),
      prompt.("u3", "Third"),
      said.("a4", "meadow-4-9", "Four")
    ])

    assert {:ok, %{items: items, turns: turns}} =
             History.page(ctx.task, :desktop, %{}, ctx.opts)

    assert Enum.map(turns, & &1.model) == ["meadow-5-2", nil, "meadow-4-9"]
    assert Enum.map(turns, & &1.turn_ref) == items |> Enum.map(& &1.turn_ref) |> Enum.uniq()

    # The model is one a row of the page names, so the page before can have none.
    assert {:ok, %{turns: [%{model: "meadow-4-9"}], next_cursor: cursor}} =
             History.page(ctx.task, :desktop, %{"limit" => 1}, ctx.opts)

    before = %{"limit" => 1, "cursor" => cursor}

    assert {:ok, %{turns: [%{model: nil} = turn]}} =
             History.page(ctx.task, :desktop, before, ctx.opts)

    assert turn.turn_ref == List.last(turns).turn_ref

    # An anchor and the page read after it can both name the page's first turn.
    File.write!(ctx.task.source_path, [prompt.("u1", "First"), said.("a1", "meadow-4-9", "One")])
    assert {:ok, _, _, read} = History.anchor(ctx.task, :desktop, ctx.opts)

    assert {:ok, %{turns: [%{model: "meadow-4-9"}], next_cursor: nil}} =
             History.page(ctx.task, :desktop, %{}, [read: read] ++ ctx.opts)
  end

  # An output names its own record, so neither a transcript that grew nor the
  # size of the page it was named on changes what it opens.
  test "an output opens from a page of any size after the session went on", ctx do
    File.write!(ctx.task.source_path, transcript(12))
    small = outputs(ctx, %{"limit" => 1})
    large = outputs(ctx, %{"limit" => 50})
    File.write!(ctx.task.source_path, transcript(12), [:append])
    key = ctx.opts[:reference]
    assert length(small) == 12 and length(large) == 12

    for {"result-" <> n, id} <- small ++ large,
        do: assert({:ok, %{bytes: ^n}} = History.output(ctx.task, key, id, ctx.opts))
  end

  defp outputs(ctx, request) do
    for %{output_id: id, item_id: item} <- ctx |> pages(request, [], 600) |> Enum.concat(),
        do: {item, id}
  end

  test "a Codex message lists its pictures and the files Fermix named after it" do
    copies = "/copies"
    text = "Check these\n\nAttached files:\n- notes.txt: /copies/t1/notes.txt"

    message = %{
      "type" => "userMessage",
      "content" => [
        %{"type" => "text", "text" => text},
        %{"type" => "localImage", "path" => "/copies/p1.png"},
        %{"type" => "image", "url" => "data:image/png;base64,AAAA"},
        # As Codex gives one it was asked to leave out (`deferImages`).
        %{
          "type" => "image",
          "imageRef" => %{"turnId" => "t1", "itemId" => "u1", "index" => 3}
        }
      ]
    }

    assert [%{kind: "user", text: "Check these", attachments: chips}] =
             Codex.items(message, :desktop, %{copies: copies})

    picture = %{kind: "picture"}
    assert chips == [picture, picture, picture, %{kind: "file", name: "notes.txt"}]
    refute inspect(chips) =~ "/copies"
  end

  test "a page token belongs to one grant, display class and transcript, and reads on while it grows",
       ctx do
    path = ctx.task.source_path
    File.write!(path, assistant("First") <> assistant("Second"))

    assert {:ok, %{items: [%{text: "Second"}], next_cursor: token}} =
             History.page(ctx.task, :desktop, %{"limit" => 1}, ctx.opts)

    req = %{"cursor" => token}
    assert {:error, :stale_page} = History.page(ctx.task, :phone, req, ctx.opts)
    other = put_in(ctx.opts, [:reference, :aad], "different-owner-or-revision")
    assert {:error, :stale_page} = History.page(ctx.task, :desktop, req, other)
    assert {:error, _} = Jason.decode(Base.url_decode64!(token, padding: false))

    # The session is written while the app pages: its row moved, its place did not.
    File.write!(path, assistant("Third"), [:append])
    grown = Map.put(ctx.task, :revision, 3)

    assert {:ok, %{items: [%{text: "First"}], next_cursor: nil}} =
             History.page(grown, :desktop, req, ctx.opts)

    # Cut shorter than that place, it is not the transcript the page was of.
    File.write!(path, "")
    assert {:error, :stale_page} = History.page(grown, :desktop, req, ctx.opts)

    # A transcript written anew is another file: its places are not this one's.
    fresh = path <> ".new"
    File.write!(fresh, assistant("First") <> assistant("Rewritten"))
    File.rename!(fresh, path)
    assert {:error, :stale_page} = History.page(grown, :desktop, req, ctx.opts)
  end

  test "a Codex history page reads on at the same item while the session is written" do
    home = SafeRm.make_tmp_dir!("code-codex-pages")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    turns = Path.join(home, "turns.json")

    said =
      &%{"type" => "userMessage", "id" => &1, "content" => [%{"type" => "text", "text" => &2}]}

    reply = &%{"type" => "agentMessage", "id" => &1, "text" => &2}

    first = %{
      "id" => "turn-1",
      "items" => [said.("u1", "Count"), reply.("m1", "One"), reply.("m2", "Two")]
    }

    second = %{"id" => "turn-2", "items" => [said.("u2", "Again")]}
    older = Path.join(home, "older.json")
    page_of = &Jason.encode!(%{"data" => &1, "nextCursor" => &2})
    put = &File.write!(turns, page_of.(&1, nil))
    put.([second, first])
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
        *'"cursor":"older"'*) printf '{"id":%s,"result":%s}\\n' "$id" "$(cat #{older})" ;;
        *'"thread/turns/list"'*) printf '{"id":%s,"result":%s}\\n' "$id" "$(cat #{turns})" ;;
        *) exit 1 ;;
      esac
    done
    """)

    File.chmod!(stub, 0o700)

    opts =
      [
        worker: start_supervised!({FermixCore.Coding.Executor.WorkerManager, name: nil}),
        home: home,
        user: "owner",
        path: "/bin:/usr/bin",
        find_executable: fn name -> if name == "codex", do: stub end,
        codex_home: Path.join(home, "codex-state"),
        system_root: home,
        reference: %{key: :crypto.strong_rand_bytes(32), aad: "one-owner"}
      ] ++ CodexReaders.start!()

    task = %{task_id: "t", native_id: "session", agent: "codex", cwd: nil}

    assert {:ok, %{items: [%{text: "Two"}, %{text: "Again"}] = page, next_cursor: cursor} = read} =
             History.page(task, :phone, %{"limit" => 2}, opts)

    [one, two] = Enum.map(page, & &1.turn_ref)
    assert one != two
    assert read.turns == [%{turn_ref: one, model: nil}, %{turn_ref: two, model: nil}]

    # The newest turn grows and a new one starts before the next page.
    put.([
      %{"id" => "turn-3", "items" => [said.("u3", "Later")]},
      %{second | "items" => second["items"] ++ [reply.("m3", "Done")]},
      first
    ])

    assert {:ok, %{items: [%{text: "Count"}, %{text: "One"}] = rest, next_cursor: nil}} =
             History.page(task, :phone, %{"cursor" => cursor}, opts)

    assert [^one, ^one] = Enum.map(rest, & &1.turn_ref)

    # Newer turns can push the turn to an older page, and only a few are read for it.
    newest = for n <- 5..3//-1, do: %{"id" => "turn-#{n}", "items" => [said.("u#{n}", "Later")]}
    File.write!(turns, page_of.(newest, "older"))
    File.write!(older, page_of.([second, first], nil))

    assert {:ok, %{items: ^rest, next_cursor: nil}} =
             History.page(task, :phone, %{"cursor" => cursor}, opts)

    File.write!(older, page_of.([second], "older"))
    assert {:error, :stale_page} = History.page(task, :phone, %{"cursor" => cursor}, opts)

    # A turn whose items were taken back holds no place to read on from.
    put.([%{"id" => "turn-3", "items" => [said.("u3", "Later")]}])
    assert {:error, :stale_page} = History.page(task, :phone, %{"cursor" => cursor}, opts)
  end

  test "one native block spanning multiple pages cannot hide the final reply", ctx do
    blocks = for n <- 1..5, do: %{type: "text", text: "#{n}" <> String.duplicate("x", 7700)}
    File.write!(ctx.task.source_path, assistant(blocks) <> assistant("Last"))
    opts = ctx.opts

    assert {:ok, %{items: a, next_cursor: one}} =
             History.page(ctx.task, :phone, %{"limit" => 2}, opts)

    assert length(a) == 2

    assert {:ok, %{items: b, next_cursor: two}} =
             History.page(ctx.task, :phone, %{"cursor" => one, "limit" => 2}, opts)

    assert length(b) == 2 and one != two

    assert {:ok, %{items: c, next_cursor: nil}} =
             History.page(ctx.task, :phone, %{"cursor" => two, "limit" => 2}, opts)

    assert Enum.map(c ++ b ++ a, &String.first(&1.text)) == ~w(1 2 3 4 5 L)
  end

  test "a message longer than one read, such as one carrying a picture, is read whole", ctx do
    data = Base.encode64(:crypto.strong_rand_bytes(600_000))
    picture = %{type: "image", source: %{type: "base64", media_type: "image/png", data: data}}
    content = [picture, %{type: "text", text: "What is this?"}]
    row = %{sessionId: @id, type: "user", uuid: "user-1", message: %{content: content}}
    asked = Jason.encode!(row) <> "\n"
    assert byte_size(asked) > 524_288
    File.write!(ctx.task.source_path, asked <> assistant("A chart"))

    assert {:ok, %{items: [user, reply], next_cursor: nil}} =
             History.page(ctx.task, :phone, %{}, ctx.opts)

    assert %{kind: "user", text: "What is this?", attachments: [%{kind: "picture"}]} = user
    assert %{kind: "reply", text: "A chart"} = reply
  end

  test "a long message is read in growing steps, not in one read of the longest line", ctx do
    data = Base.encode64(:crypto.strong_rand_bytes(450_000))
    asked = user_line(data)

    earlier =
      String.duplicate(assistant("A chart"), div(3_000_000, byte_size(assistant("A chart"))))

    File.write!(ctx.task.source_path, earlier <> asked)

    {lengths, {:ok, %{items: items, next_cursor: token}}} = reads(ctx, %{"limit" => 1})
    assert [%{kind: "user", text: "What is this?"}] = items
    assert is_binary(token)

    # The bytes read stay near the line's own length, not the file's rest.
    assert Enum.sum(lengths) < 2 * byte_size(asked)
    assert Enum.max(lengths) <= 1_048_576
  end

  defp user_line(data) do
    picture = %{type: "image", source: %{type: "base64", media_type: "image/png", data: data}}
    content = [picture, %{type: "text", text: "What is this?"}]
    row = %{sessionId: @id, type: "user", uuid: "user-1", message: %{content: content}}
    Jason.encode!(row) <> "\n"
  end

  # The sizes of the reads one page takes, and the page. A process does not
  # see its own calls traced, so a reader of the test's own reads the page.
  defp reads(ctx, request) do
    test = self()

    reader =
      spawn_link(fn ->
        receive do
          :read -> send(test, {:page, History.page(ctx.task, :phone, request, ctx.opts)})
        end
      end)

    session = :trace.session_create(:history_reads, self(), [])
    assert :trace.function(session, {:file, :pread, 3}, true, [:local]) == 1
    assert :trace.process(session, reader, true, [:call]) == 1
    send(reader, :read)
    assert_receive {:page, page}, 10_000
    ref = :trace.delivered(session, :all)
    assert_receive {:trace_delivered, :all, ^ref}, 10_000
    :trace.session_destroy(session)
    {read_lengths([]), page}
  end

  defp read_lengths(acc) do
    receive do
      {:trace, _, :call, {:file, :pread, [_, _, length]}} -> read_lengths([length | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "a line past the longest a read takes leaves a gap and later records remain reachable",
       ctx do
    huge = assistant(String.duplicate(@secret, 1_200_000))
    assert byte_size(huge) > 16_777_216
    prompt = row("u1", %{type: "user", message: %{content: "Go on"}})
    File.write!(ctx.task.source_path, prompt <> huge <> assistant("Still visible"))

    # The gap comes once, and no item after it has a turn: the line can have
    # been the owner's next message.
    assert [first, [gap], [last]] = pages(ctx, %{})
    assert [%{kind: "user", text: "Go on", turn_ref: _}] = first
    assert %{kind: "gap", reason: "item_too_large", item_id: id} = gap
    assert %{text: "Still visible"} = last
    refute Map.has_key?(last, :turn_ref) or Map.has_key?(gap, :turn_ref)

    # A tail names the same gap, once the line it met has its end.
    all = File.read!(ctx.task.source_path)
    File.write!(ctx.task.source_path, prompt)
    {:ok, at, _, _} = History.anchor(ctx.task, :phone, ctx.opts)
    File.write!(ctx.task.source_path, all)

    assert [%{kind: "gap", item_id: ^id}, %{text: "Still visible"} = shown] =
             followed(ctx, at, 10)

    refute Map.has_key?(shown, :turn_ref)
  end

  # What a tail reads from `at` until it gives items.
  defp followed(ctx, at, reads) when reads > 0 do
    case History.since(ctx.task, :phone, at, ctx.opts) do
      {:ok, [], next} -> followed(ctx, next, reads - 1)
      {:ok, items, _next} -> items
    end
  end

  # An app's paging, on through empty pages while a cursor is present: every
  # page, the oldest first.
  defp pages(ctx, request, held \\ [], most \\ 100) when length(held) < most do
    {:ok, page} = History.page(ctx.task, :phone, request, ctx.opts)
    held = [page.items | held]

    if page.next_cursor,
      do: pages(ctx, Map.put(request, "cursor", page.next_cursor), held, most),
      else: held
  end

  test "an invalid entry leaves a visible gap without losing later content", ctx do
    bytes = "corrupt-transcript-entry\n" <> assistant("Still here")
    File.write!(ctx.task.source_path, bytes)

    assert {:ok,
            %{
              items: [
                %{kind: "gap", reason: "invalid_record"},
                %{kind: "reply", text: "Still here"}
              ],
              next_cursor: nil
            }} = History.page(ctx.task, :phone, %{}, ctx.opts)
  end

  test "a reply longer than a page comes whole on a page of its own", ctx do
    long = String.duplicate("word ", 40_000)
    bytes = assistant("Before") <> assistant(long) <> assistant("After")
    File.write!(ctx.task.source_path, bytes)
    page = &History.page(ctx.task, :phone, %{"cursor" => &1}, ctx.opts)

    assert {:ok, %{items: [%{text: "After"}], next_cursor: first}} = page.(nil)
    assert {:ok, %{items: [%{text: ^long} = reply], next_cursor: second}} = page.(first)
    refute Map.has_key?(reply, :truncated)
    assert {:ok, %{items: [%{text: "Before"}], next_cursor: nil}} = page.(second)
  end

  test "a text past its bound is cut at a whole character and says so, however JSON writes it",
       ctx do
    File.write!(ctx.task.source_path, assistant("a" <> String.duplicate("é", 200_000)))
    cut = "a" <> String.duplicate("é", 131_071)

    assert {:ok, %{items: [%{text: ^cut, truncated: true}]}} =
             History.page(ctx.task, :phone, %{}, ctx.opts)

    # JSON writes each of these as six bytes, and the item still fits a line.
    File.write!(ctx.task.source_path, assistant(String.duplicate(<<1>>, 250_000)))

    assert {:ok, %{items: [%{text: text, truncated: true}]} = page} =
             History.page(ctx.task, :phone, %{}, ctx.opts)

    assert byte_size(text) == 100_000

    assert {:ok, _line} =
             Protocol.encode_event(%{type: "coding_result", request_id: "r", result: page})
  end

  # The worker computes a live item's ID without knowing the task, so an ID
  # is a function of its record alone: the live view, history and a tail
  # give the same one.
  test "every item a row gives has an ID that stays the same each time the row is read" do
    call = %{"type" => "tool_use", "id" => "call-1", "name" => "Bash", "input" => %{}}
    text = %{"type" => "text", "text" => "Looking"}
    row = %{"uuid" => "row-1", "type" => "assistant", "message" => %{"content" => [text, call]}}
    items = Claude.items(row, :desktop)
    assert [%{kind: "reply", item_id: reply}, %{kind: "command", item_id: "call-1"}] = items
    assert byte_size(reply) == 43
    refute reply =~ "row-1"
    assert Claude.items(row, :desktop) == items
    assert Enum.map(Claude.items(row, :phone), & &1.item_id) == [reply, "call-1"]
    refute hd(Claude.items(%{row | "uuid" => "row-2"}, :desktop)).item_id == reply

    thinking = %{"type" => "reasoning", "id" => "rs_1", "summary" => ["One", "Two"]}
    assert [%{item_id: "rs_1"}, %{item_id: "rs_1:1"}] = Codex.items(thinking, :desktop)
    reply = %{"type" => "agentMessage", "id" => "msg_1", "text" => "Done"}
    assert [%{item_id: "msg_1"}] = Codex.items(reply, :phone)
  end

  test "a tail starts after the last whole line, in the turn of the last prompt, and reads on as history does",
       ctx do
    prompt = row("u1", %{type: "user", message: %{content: "Fix the rounding"}})

    File.write!(
      ctx.task.source_path,
      prompt <> row("a1", assistant_body("Looking")) <> ~s({"partial)
    )

    whole = byte_size(prompt) + byte_size(row("a1", assistant_body("Looking")))

    assert {:ok, {^whole, %{turn: turn}} = at, path, _} =
             History.anchor(ctx.task, :desktop, ctx.opts)

    assert Path.basename(path) == @id <> ".jsonl"
    assert is_binary(turn)

    File.write!(ctx.task.source_path, prompt <> row("a1", assistant_body("Looking")))
    File.write!(ctx.task.source_path, row("a2", assistant_body("Done")) <> ~s({"half), [:append])

    assert {:ok, [done], {_, %{turn: ^turn}} = after_done} =
             History.since(ctx.task, :desktop, at, ctx.opts)

    assert %{kind: "reply", text: "Done", turn_ref: ^turn, item_id: id} = done

    assert {:ok, [], ^after_done} = History.since(ctx.task, :desktop, after_done, ctx.opts)

    File.write!(
      ctx.task.source_path,
      ~s(" : 1}\n) <> row("u2", %{type: "user", message: %{content: "Next"}}),
      [:append]
    )

    assert {:ok, [%{kind: "user", turn_ref: next}], _} =
             History.since(ctx.task, :phone, after_done, ctx.opts)

    refute next == turn
    assert {:ok, %{items: page}} = History.page(ctx.task, :desktop, %{}, ctx.opts)
    assert Enum.find(page, &(&1[:text] == "Done")) == done
    assert Enum.find(page, &(&1[:item_id] == id)) == done
  end

  test "a history page ends before a line the agent is still writing, and a tail shows it once whole",
       ctx do
    prompt = row("u1", %{type: "user", message: %{content: "Fix the rounding"}})
    File.write!(ctx.task.source_path, ~s({"half))

    assert {:ok, %{items: [], next_cursor: nil}} =
             History.page(ctx.task, :desktop, %{}, ctx.opts)

    File.write!(ctx.task.source_path, prompt <> ~s({"half))
    assert {:ok, at, _, _} = History.anchor(ctx.task, :desktop, ctx.opts)

    assert {:ok, %{items: [%{kind: "user"}], next_cursor: nil}} =
             History.page(ctx.task, :desktop, %{}, ctx.opts)

    File.write!(ctx.task.source_path, prompt <> row("a1", assistant_body("Done")))

    assert {:ok, [%{kind: "reply", text: "Done"}], _} =
             History.since(ctx.task, :desktop, at, ctx.opts)
  end

  defp row(uuid, body),
    do: Jason.encode!(Map.merge(body, %{sessionId: @id, uuid: uuid})) <> "\n"

  defp assistant_body(text),
    do: %{type: "assistant", message: %{content: [%{type: "text", text: text}]}}

  defp assistant(content) do
    Jason.encode!(%{sessionId: @id, type: "assistant", message: %{content: content}}) <> "\n"
  end

  test "Claude history pages do not forward thinking signatures, usage, hidden blocks or live handles",
       ctx do
    data = [
      %{type: "user", message: %{content: "Show the changes"}},
      %{
        type: "assistant",
        message: %{
          content: [
            %{type: "thinking", thinking: @secret, signature: @secret},
            %{type: "text", text: "Done."}
          ],
          usage: %{output_tokens: 21}
        }
      },
      %{
        type: "assistant",
        message: %{
          content: [
            %{type: "tool_use", name: "Bash", input: %{command: "mix test", credentials: @secret}}
          ]
        }
      },
      %{type: "user", message: %{content: [%{type: "tool_result", content: @secret}]}},
      %{type: "assistant", message: %{content: "Final message"}}
    ]

    body =
      Enum.map_join(data, "", fn row -> Jason.encode!(Map.put(row, :sessionId, @id)) <> "\n" end)

    File.write!(ctx.task.source_path, body)
    opts = ctx.opts

    assert {:ok, %{items: first, next_cursor: cursor}} =
             History.page(ctx.task, :phone, %{"limit" => 2}, opts)

    assert [%{kind: "tool_result"}, %{kind: "reply", text: "Final message"}] = first
    assert is_binary(cursor)

    assert {:ok, %{items: next, next_cursor: nil}} =
             History.page(ctx.task, :phone, %{"cursor" => cursor}, opts)

    assert [%{kind: "user", text: "Show the changes"}, %{text: "Done."}, %{kind: "command"}] =
             next

    refute inspect(first ++ next) =~ @secret
    refute inspect(first ++ next) =~ "usage"
    assert {:error, :stale_page} = History.page(ctx.task, :phone, %{"cursor" => "forged"}, opts)
    File.write!(ctx.task.source_path, "{}\n")
    assert {:error, :stale_page} = History.page(ctx.task, :phone, %{"cursor" => cursor}, opts)
  end

  # A session Fermix started while its first turn runs, before discovery
  # has stored its transcript's path.
  defp first_turn(task, root),
    do:
      Map.merge(task, %{
        source_path: nil,
        cwd: root,
        source: "code",
        active_turn_id: "turn-1",
        last_result: nil
      })

  # Claude Code writes a new session's transcript only once its first turn
  # runs, and Fermix knows the session's ID only once Claude Code opened it:
  # until then a page is empty, with no cursor to follow.
  test "a new session's history is an empty page until Claude writes it", ctx do
    task = first_turn(ctx.task, ctx.root)
    # One that a chat's or a job's run started here is as new.
    run = Map.merge(task, %{source: "one_shot", of_run: true})

    for unwritten <- [%{task | native_id: nil}, task, run], client <- [:phone, :desktop] do
      assert {:ok, %{task_id: "t", items: [], next_cursor: nil}} =
               History.page(unwritten, client, %{}, ctx.opts)
    end

    rows = [
      %{type: "user", uuid: "u-1", message: %{content: "Count the crates"}},
      %{type: "assistant", uuid: "a-1", message: %{content: "Twelve"}}
    ]

    line = &(Jason.encode!(Map.merge(&1, %{sessionId: @id, cwd: ctx.root})) <> "\n")
    File.write!(ctx.task.source_path, Enum.map_join(rows, "", line))

    assert {:ok, %{items: [%{kind: "user", text: "Count the crates"}, %{kind: "reply"}]}} =
             History.page(task, :phone, %{}, ctx.opts)
  end

  # Only a session Fermix started has no history to verify, and only until
  # its first turn ends; a file that is there must still be its own.
  test "history that is missing elsewhere, or there and not the session's own, is unavailable",
       ctx do
    task = first_turn(ctx.task, ctx.root)

    for other <- [
          %{task | source: "cli"},
          # A run worked in it outside Code.
          Map.merge(task, %{source: "one_shot", of_run: false}),
          %{task | active_turn_id: nil, last_result: "completed"},
          %{task | last_result: "failed"},
          # The turn its row names is one a terminal waits in.
          Map.put(task, :terminal_cards, true)
        ] do
      assert {:error, :history_unavailable} = History.page(other, :phone, %{}, ctx.opts)
    end

    target = Path.join(ctx.root, "elsewhere")
    File.write!(target, Jason.encode!(%{sessionId: @id, cwd: ctx.root}) <> "\n")
    File.ln_s!(target, ctx.task.source_path)
    assert {:error, :history_unavailable} = History.page(task, :phone, %{}, ctx.opts)
  end

  test "a new Codex session's history is empty until Codex can read its thread" do
    home = SafeRm.make_tmp_dir!("code-new-thread")
    on_exit(fn -> SafeRm.rm_rf!(home) end)

    turn = %{
      "id" => "turn-1",
      "items" => [
        %{
          "type" => "userMessage",
          "id" => "u1",
          "content" => [%{"type" => "text", "text" => "Sort the crates"}]
        },
        %{"type" => "agentMessage", "id" => "m1", "text" => "Sorted"}
      ]
    }

    turns = Jason.encode!(%{"data" => [turn], "nextCursor" => nil})
    stub = Path.join(home, "codex")

    File.write!(stub, """
    #!/bin/sh
    set -eu
    if [ "$1" = --version ]; then echo 'codex-cli 0.178.0'; exit 0; fi
    IFS= read -r initialize
    echo '{"id":1,"result":{"userAgent":"codex-cli/0.178.0"}}'
    IFS= read -r initialized
    while IFS= read -r line; do
      printf '%s\\n' "$line" >> "$HOME/requests"
      id=${line#*'"id":'}; id=${id%%[!0-9]*}
      case "$line" in
        *'"thread/read"'*)
          if [ -f "$HOME/written" ]; then
            printf '{"id":%s,"result":{"thread":{"id":"thread-new"}}}\\n' "$id"
          else
            printf '{"id":%s,"error":{"code":-32600,"message":"no rollout found for thread id thread-new"}}\\n' "$id"
          fi
          ;;
        *'"thread/turns/list"'*) printf '{"id":%s,"result":%s}\\n' "$id" '#{turns}' ;;
        *) exit 1 ;;
      esac
    done
    """)

    File.chmod!(stub, 0o700)

    opts =
      [
        worker: start_supervised!({FermixCore.Coding.Executor.WorkerManager, name: nil}),
        home: home,
        user: "owner",
        path: "/bin:/usr/bin",
        find_executable: fn name -> if name == "codex", do: stub end,
        codex_home: Path.join(home, "codex-state"),
        system_root: home,
        reference: %{key: :crypto.strong_rand_bytes(32), aad: "one-owner"}
      ] ++ CodexReaders.start!()

    task =
      first_turn(%{task_id: "t", native_id: "thread-new", agent: "codex"}, nil)

    assert {:ok, %{task_id: "t", items: [], next_cursor: nil}} =
             History.page(%{task | native_id: nil}, :desktop, %{}, opts)

    refute File.exists?(Path.join(home, "requests"))

    # A thread whose rollout the computer has seen is there to be read.
    observed = %{task | source_path: Path.join(home, "rollout-thread-new.jsonl")}
    assert {:error, :history_unavailable} = History.page(observed, :desktop, %{}, opts)

    assert {:ok, %{task_id: "t", items: [], next_cursor: nil}} =
             History.page(task, :desktop, %{}, opts)

    File.write!(Path.join(home, "written"), "")

    assert {:ok, %{items: [%{kind: "user", text: "Sort the crates"}, %{kind: "reply"}]}} =
             History.page(task, :desktop, %{}, opts)
  end

  test "a substituted history path cannot leave the CLI profile", ctx do
    target = Path.join(ctx.root, "elsewhere")
    File.write!(target, "{}\n")
    File.ln_s!(target, ctx.task.source_path)

    assert {:error, :history_unavailable} =
             History.page(ctx.task, :desktop, %{}, ctx.opts)
  end
end
