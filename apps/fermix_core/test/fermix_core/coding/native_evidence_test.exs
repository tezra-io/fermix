defmodule FermixCore.Coding.NativeEvidenceTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Executor.NativeEvidence
  alias FermixTestSupport.SafeRm

  setup do
    root = SafeRm.make_tmp_dir!("coding-observed")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    id = "00000000-0000-4000-9000-123456789012"
    dir = Path.join(root, "sessions")
    File.mkdir_p!(dir)

    task = %{
      agent: "codex",
      cwd: root,
      native_id: id,
      source_path: Path.join(dir, "rollout-#{id}.jsonl")
    }

    %{root: root, task: task}
  end

  test "Codex matches only a start and terminal for the same native turn, profile and checkout",
       c do
    t = c.task
    start = %{type: "event_msg", payload: %{type: "task_started", turn_id: "t1"}}
    meta = %{type: "session_meta", payload: %{cwd: c.root, id: t.native_id}}

    done = %{
      type: "event_msg",
      payload: %{
        type: "task_complete",
        turn_id: "t1",
        completed_at: 123,
        last_agent_message: "not forwarded"
      }
    }

    save(t, [meta, start])

    assert {:ok, %{native_turn: "t1", outcome: :running}} =
             NativeEvidence.read(t, nil, dir: c.root)

    save(t, [meta, start, done, %{start | payload: %{start.payload | turn_id: "t2"}}])
    assert {:ok, %{outcome: "completed"} = result} = NativeEvidence.read(t, "t1", dir: c.root)
    refute inspect(result) =~ "not forwarded"

    assert {:ok, %{native_turn: "t2", outcome: :running}} =
             NativeEvidence.read(t, nil, dir: c.root)

    assert {:error, _} = NativeEvidence.read(t, "other", dir: c.root)
    assert {:error, _} = NativeEvidence.read(%{t | native_id: "different"}, "t1", dir: c.root)
    assert {:error, _} = NativeEvidence.read(%{t | cwd: "/wrong"}, "t1", dir: c.root)
    error = Map.put(done.payload, :error, %{message: "private rejection"})
    save(t, [meta, start, %{done | payload: error}])
    assert {:ok, %{outcome: "failed"} = rejection} = NativeEvidence.read(t, "t1", dir: c.root)
    refute inspect(rejection) =~ "private"
    save(t, [meta, start, %{done | payload: %{done.payload | type: "turn_aborted"}}])
    assert {:ok, %{outcome: "interrupted"}} = NativeEvidence.read(t, "t1", dir: c.root)
    save(t, [meta, start, %{done | payload: %{done.payload | turn_id: "other"}}])
    assert {:ok, %{outcome: :running}} = NativeEvidence.read(t, "t1", dir: c.root)
  end

  # A Claude session's transcript, its rows as Claude Code writes them.
  defp claude(c),
    do: %{c.task | agent: "claude", source_path: Path.join(c.root, c.task.native_id <> ".jsonl")}

  defp row(t, fields),
    do: Map.merge(%{sessionId: t.native_id, cwd: t.cwd, isSidechain: false}, fields)

  defp asked(t, id, parent),
    do: row(t, %{type: "user", uuid: id, parentUuid: parent, message: %{content: "a prompt"}})

  defp said(t, id, parent, stop \\ "end_turn"),
    do: row(t, %{type: "assistant", uuid: id, parentUuid: parent, message: %{stop_reason: stop}})

  defp outcome(t, c, rows, turn \\ "u1") do
    save(t, rows)
    with {:ok, %{outcome: outcome}} <- NativeEvidence.read(t, turn, dir: c.root), do: outcome
  end

  test "Claude requires the exact prompt ancestry and session, never a tool result or sidechain",
       c do
    t = claude(c)
    user = asked(t, "u1", nil)
    answer = said(t, "a", "u1")
    assert outcome(t, c, [user]) == :running
    save(t, [user, answer])

    assert {:ok, %{native_turn: "u1", outcome: "completed"}} =
             NativeEvidence.read(t, nil, dir: c.root)

    for invalid <- [
          %{answer | parentUuid: "other"},
          %{answer | isSidechain: true},
          %{answer | message: %{stop_reason: "tool_use"}},
          %{answer | sessionId: "another"}
        ],
        do: assert(outcome(t, c, [user, invalid]) == :running)
  end

  test "a command Claude has not answered is not the session's latest turn", c do
    t = claude(c)
    command = %{message: %{content: "<command-name>/shelf</command-name>"}}
    command = Map.merge(asked(t, "c1", "a1"), command)
    rows = [asked(t, "u1", nil), said(t, "a1", "u1"), command]
    latest = fn -> NativeEvidence.read(t, nil, dir: c.root) end
    save(t, rows)
    assert {:ok, %{native_turn: "u1", outcome: "completed"}} = latest.()
    save(t, rows ++ [said(t, "a2", "c1", "tool_use")])
    assert {:ok, %{native_turn: "c1", outcome: :running}} = latest.()
  end

  # In a terminal that stays open Claude Code writes `last-prompt` as each
  # request starts, so it never names the reply that ended the turn.
  test "a Claude turn ends with its agent's own word, whatever record Claude Code writes after it",
       c do
    t = claude(c)
    call = said(t, "a1", "u1", "tool_use")

    result =
      row(t, %{
        type: "user",
        uuid: "r1",
        parentUuid: "a1",
        message: %{content: [%{type: "tool_result", content: "4 crates"}]}
      })

    pointer = %{type: "last-prompt", sessionId: t.native_id, leafUuid: "r1"}
    hooks = row(t, %{type: "system", subtype: "stop_hook_summary", uuid: "s1", parentUuid: "a2"})
    time = row(t, %{type: "system", subtype: "turn_duration", uuid: "s2", parentUuid: "s1"})
    working = [asked(t, "u1", nil), call, result, pointer]
    assert outcome(t, c, working) == :running
    done = working ++ [said(t, "a2", "r1"), hooks, time]
    assert outcome(t, c, done) == "completed"

    # The next prompt goes on from it, and is a turn of its own.
    next = done ++ [asked(t, "u2", "s2"), said(t, "a3", "u2", "tool_use")]
    assert outcome(t, c, next) == "completed"
    assert outcome(t, c, next, "u2") == :running

    # What Claude Code writes in the user's name there, a caveat before a
    # command or a Stop hook's words, is no work: the agent going on is.
    note = row(t, %{type: "user", uuid: "m1", parentUuid: "s2", isMeta: true})
    noted = done ++ [Map.put(note, :message, %{content: "Run the tests"})]
    assert outcome(t, c, noted) == "completed"
    assert outcome(t, c, noted ++ [said(t, "a3", "m1", "tool_use")]) == :running
  end

  test "a Claude turn is judged however long its session's first record is", c do
    t = claude(c)
    picture = %{type: "image", source: %{data: String.duplicate("a", 300_000)}}
    words = %{type: "text", text: "What is in it?"}
    first = %{asked(t, "u1", nil) | message: %{content: [picture, words]}}
    assert outcome(t, c, [first, said(t, "a1", "u1")], nil) == "completed"
  end

  test "a Claude turn someone stopped, or that Claude Code gave up on, has ended", c do
    t = claude(c)
    stopped = %{content: [%{type: "text", text: "[Request interrupted by user]"}]}
    stop = row(t, %{type: "user", uuid: "i1", parentUuid: "a1", message: stopped})
    working = [asked(t, "u1", nil), said(t, "a1", "u1", "tool_use")]
    assert outcome(t, c, working ++ [stop]) == "interrupted"

    refused = Map.put(said(t, "e1", "a1", "stop_sequence"), :isApiErrorMessage, true)
    assert outcome(t, c, working ++ [refused]) == "failed"
    # Sent back to work beside a stop, it is at work again.
    assert outcome(t, c, working ++ [stop, said(t, "a2", "i1", "tool_use")]) == :running
  end

  test "a turn that wrote many megabytes is still found by its own start", c do
    t = claude(c)

    # Two thousand tool calls of about 1 KiB each, in the one turn.
    steps =
      for n <- 1..2_000 do
        parent = if n == 1, do: "u1", else: "c#{n - 1}"
        Map.put(said(t, "c#{n}", parent, "tool_use"), :padding, String.duplicate("a", 1_000))
      end

    working = [asked(t, "u0", nil), said(t, "a0", "u0"), asked(t, "u1", "a0") | steps]
    save(t, working)

    assert {:ok, %{native_turn: "u1", outcome: :running}} =
             NativeEvidence.read(t, nil, dir: c.root)

    assert outcome(t, c, working ++ [said(t, "a1", "c2000")]) == "completed"

    meta = %{type: "session_meta", payload: %{cwd: c.root, id: c.task.native_id}}
    start = %{type: "event_msg", payload: %{type: "task_started", turn_id: "t1"}}
    noise = for _ <- 1..2_000, do: %{type: "item", padding: String.duplicate("a", 1_000)}
    done = %{type: "task_complete", turn_id: "t1", completed_at: 123}
    codex = [meta, start | noise]
    assert outcome(c.task, c, codex, nil) == :running
    ended = codex ++ [%{type: "event_msg", payload: done}]
    assert outcome(c.task, c, ended, "t1") == "completed"
  end

  test "a Claude turn whose prompt came where a command had moved to is still the session's", c do
    t = %{c.task | agent: "claude", source_path: Path.join(c.root, c.task.native_id <> ".jsonl")}
    web = Path.join(c.root, "web")
    row = &Map.merge(%{sessionId: t.native_id, cwd: web, isSidechain: false}, &1)
    user = row.(%{type: "user", uuid: "u1", message: %{content: "a private prompt"}})
    end_turn = %{stop_reason: "end_turn"}
    answer = row.(%{type: "assistant", uuid: "a", parentUuid: "u1", message: end_turn})
    save(t, [user])

    assert {:ok, %{native_turn: "u1", outcome: :running}} =
             NativeEvidence.read(t, nil, dir: c.root)

    save(t, [user, answer, %{type: "last-prompt", sessionId: t.native_id, leafUuid: "a"}])
    assert {:ok, %{outcome: "completed"}} = NativeEvidence.read(t, "u1", dir: c.root)
  end

  test "a Claude turn that ran through a compaction descends from its prompt, never the summary",
       c do
    t = %{c.task | agent: "claude", source_path: Path.join(c.root, c.task.native_id <> ".jsonl")}
    row = &Map.merge(%{sessionId: t.native_id, cwd: c.root, isSidechain: false}, &1)
    user = row.(%{type: "user", uuid: "u1", message: %{content: "a private prompt"}})

    step =
      row.(%{
        type: "assistant",
        uuid: "a1",
        parentUuid: "u1",
        message: %{stop_reason: "tool_use"}
      })

    boundary =
      row.(%{
        type: "system",
        subtype: "compact_boundary",
        uuid: "b1",
        parentUuid: nil,
        logicalParentUuid: "a1"
      })

    kept = row.(%{type: "attachment", uuid: "k1", parentUuid: "b1"})

    summary =
      row.(%{
        type: "user",
        uuid: "s1",
        parentUuid: "k1",
        isCompactSummary: true,
        isVisibleInTranscriptOnly: true,
        message: %{content: "This session is being continued from a previous conversation."}
      })

    answer =
      row.(%{
        type: "assistant",
        uuid: "a2",
        parentUuid: "s1",
        message: %{stop_reason: "end_turn"}
      })

    marker = %{type: "last-prompt", sessionId: t.native_id, leafUuid: "a2"}
    save(t, [user, step, boundary, kept, summary, answer, marker])

    assert {:ok, %{native_turn: "u1", outcome: "completed"}} =
             NativeEvidence.read(t, nil, dir: c.root)

    assert {:ok, %{outcome: "completed"}} = NativeEvidence.read(t, "u1", dir: c.root)
    assert {:error, :unverified_turn} = NativeEvidence.read(t, "s1", dir: c.root)

    for broken <- [Map.delete(boundary, :logicalParentUuid), %{boundary | logicalParentUuid: "x"}] do
      save(t, [user, step, broken, kept, summary, answer, marker])
      assert {:ok, %{outcome: :running}} = NativeEvidence.read(t, "u1", dir: c.root)
    end
  end

  test "partial or outside records cannot verify a turn", c do
    save(c.task, [
      %{type: "event_msg", payload: %{type: "task_complete", turn_id: "t1", completed_at: 1}}
    ])

    assert {:error, _} = NativeEvidence.read(c.task, "t1", dir: c.root)
    assert {:error, _} = NativeEvidence.read(c.task, "t1", dir: Path.join(c.root, "other"))
    File.write!(c.task.source_path, "{")
    assert {:error, _} = NativeEvidence.read(c.task, "t1", dir: c.root)
  end

  defp save(task, records),
    do: File.write!(task.source_path, Enum.map(records, &[Jason.encode!(&1), "\n"]))
end
