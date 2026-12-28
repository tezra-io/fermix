defmodule FermixCore.Coding.ExternalCompletionTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.NativeOutcomes
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.CodeProjects
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]

  setup do
    c = CodeProjects.start!()
    dir = Path.join(c.dir, ".profile")
    File.mkdir_p!(Path.join(dir, "sessions"))
    path = Path.join(dir, "sessions/rollout-test.jsonl")
    put(path, %{type: "session_meta", payload: %{id: "terminal", cwd: c.dir}})
    put(path, %{type: "event_msg", payload: %{type: "task_started", turn_id: "turn-native"}})

    assert {:ok, physical} = Folders.folder(c.dir, c.s, c.opts)

    row = %{
      cwd: physical.cwd,
      folder_id: c.folder,
      root: physical.root,
      native_id: "terminal",
      native_turn: "turn-native",
      source_path: path,
      project_id: c.project,
      updated_at: c.now,
      source: "cli",
      holder: "external"
    }

    source = Map.put(c.source, :dir, dir)
    assert {:ok, 1} = MachineStore.operation({:catalog, {:delta, source, [row]}}, server: c.store)
    active = :"external_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :unique, name: active})
    s = %{c.s | opts: Keyword.merge(c.s.opts, active: active, vendor_opts: [codex_home: dir])}
    assert {:ok, %{"rows" => [task]}} = Service.call(s, request(s, "list"))
    Map.merge(c, %{rollout: path, source: source, task: task, s: s, entry: row})
  end

  test "finish notifications are specific to one confirmed external turn, never imported retrospectively",
       c do
    assert {:ok, %{"turns" => [%{"turn_id" => key, "status" => "observed"}]}} =
             Service.call(c.s, request(c.s, "details", %{"task_id" => c.task["task_id"]}))

    assert {:ok, %{"armed" => true, "revision" => rev}} = notify(c, c.task["revision"], true)

    # Asking for word of its end leaves a session at work in its place.
    assert {:ok, %{"notify_when_finished" => true, "updated_at" => at}} =
             Service.call(c.s, request(c.s, "open", %{"task_id" => c.task["task_id"]}))

    assert at == c.task["updated_at"]
    assert {:ok, 0} = NativeOutcomes.refresh(c.source, c.store)

    observe_change(c, %{
      type: "event_msg",
      payload: %{type: "task_complete", turn_id: "other", completed_at: 8}
    })

    assert {:ok, 0} = NativeOutcomes.refresh(c.source, c.store)
    assert {:ok, %{"entries" => []}} = Service.call(c.s, request(c.s, "inbox"))

    observe_change(c, %{
      type: "event_msg",
      payload: %{type: "task_complete", turn_id: "turn-native", completed_at: 9}
    })

    assert {:ok, 1} = NativeOutcomes.refresh(c.source, c.store)
    assert {:ok, 0} = NativeOutcomes.refresh(c.source, c.store)

    assert {:ok, %{"entries" => [%{"status" => "completed"} = n]}} =
             Service.call(c.s, request(c.s, "inbox"))

    assert n["task_id"] == c.task["task_id"]

    assert {:ok, %{"revision" => latest, "turns" => [r]}} =
             Service.call(c.s, request(c.s, "details", %{"task_id" => n["task_id"]}))

    assert r["turn_id"] == key and r["status"] == "completed" and r["ended_at"] == n["at"]
    assert r["intent"] == "external" and r["turn_id"] == n["turn_id"] and latest > rev
    assert {:error, :no_live_external_turn} = notify(c, latest, true)
    assert {:ok, %{"rows" => [_]}} = Service.call(c.s, request(c.s, "list"))
  end

  test "an independently started Codex exec can signal verified failure without exposing the diagnostic",
       c do
    row = %{c.entry | source: "exec", native_id: "external-exec"}
    doc = Map.put(row, :source_path, c.rollout <> "-other.jsonl")
    put(doc.source_path, %{type: "session_meta", payload: %{id: row.native_id, cwd: row.cwd}})

    put(doc.source_path, %{
      type: "event_msg",
      payload: %{type: "task_started", turn_id: "turn-native"}
    })

    assert {:ok, 1} =
             MachineStore.operation({:catalog, {:delta, c.source, [doc]}}, server: c.store)

    assert {:ok, %{"rows" => rows}} = Service.call(c.s, request(c.s, "list"))
    task = Enum.find(rows, &(&1["task_id"] != c.task["task_id"]))
    view = %{c | entry: doc, rollout: doc.source_path, task: task}
    assert {:ok, %{"armed" => true}} = notify(view, task["revision"], true)

    observe_change(view, %{
      type: "event_msg",
      payload: %{
        type: "task_complete",
        turn_id: "turn-native",
        completed_at: 25,
        error: %{message: "private diagnostic"}
      }
    })

    assert {:ok, 1} = NativeOutcomes.refresh(view.source, view.store)

    assert {:ok, %{"entries" => [%{"status" => "failed"} = result]}} =
             Service.call(view.s, request(view.s, "inbox"))

    refute inspect(result) =~ "private"
  end

  # The notice records it by its ID alone, before the list has looked again.
  test "a turn that ended before the list knew it takes its model from the next look", c do
    put(c.rollout, %{type: "event_msg", payload: %{type: "task_started", turn_id: "turn-next"}})
    assert {:ok, %{"armed" => true}} = notify(c, c.task["revision"], true)
    ended = %{type: "task_complete", turn_id: "turn-next", completed_at: 9}
    put(c.rollout, %{type: "event_msg", payload: ended})
    assert {:ok, 1} = NativeOutcomes.refresh(c.source, c.store)

    newest = fn ->
      {:ok, %{"revision" => revision, "turns" => [turn | _]}} =
        Service.call(c.s, request(c.s, "details", %{"task_id" => c.task["task_id"]}))

      {revision, turn["status"], turn["observed_model"]}
    end

    assert {before, "completed", nil} = newest.()
    look = %{c.entry | native_turn: "turn-next"} |> Map.put(:turn_model, "gpt-5.6-codex")

    assert {:ok, 1} =
             MachineStore.operation({:catalog, {:delta, c.source, [look]}}, server: c.store)

    assert {revision, "completed", "gpt-5.6-codex"} = newest.()
    assert revision > before
  end

  # Its newest turn can read as one that never ended, such as one whose process
  # was killed: at the prompt nothing runs that could be followed.
  test "a session another app has open at its prompt has no turn to follow", c do
    live = {:holders, c.source, %{"terminal" => {:exclusive, :quiet}}, c.now + 86_400}
    assert {:ok, [_]} = MachineStore.operation({:catalog, live}, server: c.store)
    assert {:ok, %{"rows" => [row]}} = Service.call(c.s, request(c.s, "list"))
    refute "notify" in row["allowed_actions"]
    assert {:error, :no_live_external_turn} = notify(c, row["revision"], true)
  end

  test "an external watch grants neither a stop handle nor a slot, and disarming suppresses the next result",
       c do
    assert {:ok, %{"revision" => rev}} = notify(c, c.task["revision"], true)
    assert {:ok, %{count: 0}} = MachineStore.operation(:restart_snapshot, server: c.store)
    assert {:ok, %{"armed" => false}} = notify(c, rev, false)

    observe_change(c, %{
      type: "event_msg",
      payload: %{type: "task_complete", turn_id: "turn-native", completed_at: 9}
    })

    assert {:ok, 0} = NativeOutcomes.refresh(c.source, c.store)
    assert {:ok, %{"entries" => []}} = Service.call(c.s, request(c.s, "inbox"))
  end

  test "folder revocation fences a previously armed notification", c do
    assert {:ok, _} = notify(c, c.task["revision"], true)

    assert {:ok, _} =
             Service.call(
               c.s,
               request(c.s, "ungrant", %{"folder_id" => c.folder, "expected_rev" => 2})
             )

    observe_change(c, %{
      type: "event_msg",
      payload: %{type: "task_complete", turn_id: "turn-native", completed_at: 9}
    })

    assert {:ok, 0} = NativeOutcomes.refresh(c.source, c.store)
    assert {:ok, %{"entries" => []}} = Service.call(c.s, request(c.s, "inbox"))
  end

  defp observe_change(c, event) do
    put(c.rollout, event)
    row = Map.put(c.entry, :stamp, to_string(File.stat!(c.rollout).size))

    # Whether the growth moves the row is the list's concern; here only a
    # completion the next recovery reads matters.
    assert {:ok, _} =
             MachineStore.operation({:catalog, {:delta, c.source, [row]}}, server: c.store)
  end

  defp notify(c, rev, on) do
    Service.call(
      c.s,
      request(c.s, "notify", %{
        "task_id" => c.task["task_id"],
        "expected_rev" => rev,
        "notify_when_finished" => on
      })
    )
  end

  defp put(path, event), do: File.write!(path, [Jason.encode!(event), "\n"], [:append])
end
