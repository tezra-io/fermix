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

  test "Claude requires the exact prompt ancestry, session and final leaf, never a tool result or sidechain",
       c do
    t = %{c.task | agent: "claude", source_path: Path.join(c.root, c.task.native_id <> ".jsonl")}

    user = %{
      type: "user",
      sessionId: t.native_id,
      cwd: c.root,
      uuid: "u1",
      isSidechain: false,
      message: %{content: "a private prompt"}
    }

    answer = %{
      type: "assistant",
      sessionId: t.native_id,
      cwd: c.root,
      uuid: "a",
      parentUuid: "u1",
      isSidechain: false,
      message: %{stop_reason: "end_turn"}
    }

    marker = %{type: "last-prompt", sessionId: t.native_id, leafUuid: "a"}
    save(t, [user, answer])
    assert {:ok, %{outcome: :running}} = NativeEvidence.read(t, nil, dir: c.root)
    save(t, [user, answer, marker])

    assert {:ok, %{native_turn: "u1", outcome: "completed"}} =
             NativeEvidence.read(t, "u1", dir: c.root)

    for invalid <- [
          %{answer | parentUuid: "other"},
          %{answer | isSidechain: true},
          %{answer | message: %{stop_reason: "tool_use"}},
          %{answer | sessionId: "another"}
        ] do
      save(t, [user, invalid, marker])
      refute match?({:ok, %{outcome: "completed"}}, NativeEvidence.read(t, "u1", dir: c.root))
    end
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
