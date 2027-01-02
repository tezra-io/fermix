defmodule FermixCore.Coding.JournalTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Executor.ClaudeSource
  alias FermixCore.Coding.Executor.ClaudeTranscript
  alias FermixCore.Coding.Executor.ConfigReview
  alias FermixCore.Coding.Executor.NativeOutcomes
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Home.Cutover
  alias FermixCore.Coding.Home.Sync
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Segments
  alias FermixCore.Coding.Telemetry
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig
  alias FermixCore.Harness.Workspace
  alias FermixCore.Memory.Repo
  alias FermixCore.StoreSql
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  setup do
    project = SafeRm.make_tmp_dir!("code-journey")
    on_exit(fn -> SafeRm.rm_rf!(project) end)
    # The test answers the process-group probe: present until it says
    # otherwise, and no host group is ever asked about.
    test = self()
    proofs = start_supervised!(Supervisor.child_spec({Agent, fn -> %{} end}, id: :proofs))

    check = fn pgid ->
      send(test, {:probe, pgid})
      Agent.get(proofs, &Map.get(&1, pgid, :ok))
    end

    store = CodingStore.start!(group_check: check)

    repo =
      start_supervised!(
        {Repo,
         name: nil,
         enabled: true,
         database_path: Path.join(project, "home.db"),
         coding_store: store}
      )

    {:ok, context} = Cutover.ensure(server: repo)

    source = %{
      home: context.home,
      owner: "owner",
      vendor: "codex",
      account_id: "account",
      generation: "profile"
    }

    folder = %{folder_id: "folder", project_id: "project", cwd: project}
    {:ok, :active} = MachineStore.operation({:catalog, {:activate, source}}, server: store)
    {:ok, [_]} = MachineStore.operation({:catalog, {:folders, source, [folder]}}, server: store)

    {:ok, :approved} =
      MachineStore.operation({:catalog, {:grant, source, "folder", 1}}, server: store)

    claim = %{
      actor: "phone",
      home: context.home,
      owner: "owner",
      source: :code,
      roots: [project],
      cwd: project,
      folder_revision: 2,
      vendor_config: %{},
      profile: "profile",
      holder: "thread",
      generation: "lease_1",
      request_id: "req1",
      action: "start",
      digest: Protocol.digest(%{text: "synthetic prompt"}),
      limit: 1,
      expected_rev: 0,
      task_id: "task",
      turn_id: "turn",
      agent: "codex",
      project_id: "project",
      folder_id: "folder",
      title: "A small task"
    }

    %{store: store, repo: repo, context: context, claim: claim, root: project, proofs: proofs}
  end

  defp machine(ctx, op), do: MachineStore.operation(op, server: ctx.store)
  defp prove(ctx, pgid, answer), do: Agent.update(ctx.proofs, &Map.put(&1, pgid, answer))

  test "malformed provider metadata cannot take down the machine or partially change a turn",
       ctx do
    assert {:ok, {:new, r}} = machine(ctx, {:turn, {:begin, ctx.claim}})

    assert {:ok, :dispatching} =
             machine(ctx, {:dispatch, r.thread_id, r.generation, "worker", 123})

    change = fn op -> machine(ctx, {:turn, {:transition, r, op}}) end

    assert {:error, :invalid_transition} =
             change.({:bound, "native", nil, nil, %{"mode" => self()}})

    assert {:error, :invalid_transition} = change.({:bound, "native", nil, nil, %{"mode" => []}})

    assert {:error, :invalid_turn} =
             machine(ctx, {:turn, {:transition, %{}, {:observed, "event", nil}}})

    assert {:ok, :running} = change.({:bound, "native", nil, nil, %{}})

    assert {:error, :invalid_transition} =
             machine(
               ctx,
               {:turn, {:settle, Map.put(r, :usage, %{tokens: self()}), "completed", :release}}
             )

    assert {:ok, "running"} = machine(ctx, {:turn, {:state, r}})
    assert {:ok, :reaped} = machine(ctx, {:reaped, r.thread_id, r.generation, "worker", 123})

    assert {:ok, %{outcome: "completed"}} =
             machine(ctx, {:turn, {:settle, r, "completed", :release}})
  end

  test "a malformed preference leaves the writer and the selected default unchanged", ctx do
    save = fn choice ->
      machine(ctx, {:catalog, {:save_preference, ctx.claim, "codex", 0, choice}})
    end

    assert {:error, :invalid_permission} = save.(%{"sandbox" => self()})
    assert {:ok, %{revision: 1}} = save.(%{"sandbox" => "read-only"})
  end

  test "accepting Stop withdraws live questions before the worker reports its outcome", ctx do
    assert {:ok, {:new, r}} = machine(ctx, {:turn, {:begin, ctx.claim}})

    assert {:ok, :dispatching} =
             machine(ctx, {:dispatch, r.thread_id, r.generation, "worker", 123})

    change = fn op -> machine(ctx, {:turn, {:transition, r, op}}) end
    assert {:ok, :running} = change.({:bound, "native", nil, nil, %{}})
    assert {:ok, _} = change.({:question, "a", "digest1", "worker"})
    assert {:ok, %{revision: rev}} = change.({:question, "b", "digest2", "worker"})
    assert {:error, {:stale_revision, ^rev}} = change.({:stopping, rev - 1})
    assert {:ok, :stopping} = change.({:stopping, rev})
    assert {:ok, events} = machine(ctx, {:journal, {:pending, ctx.claim.home}})
    assert Enum.map(events, & &1.kind) == ~w(request request resolved resolved)
    # One that only withdraws names neither an agent nor a time.
    assert Enum.map(events, & &1.agent) == ["codex", "codex", nil, nil]
    assert [_, _, nil, nil] = Enum.map(events, & &1.at)
    assert for(e <- events, e.kind == "resolved", do: e.subject) |> Enum.sort() == ~w(a b)
    assert {:error, :already_resolved} = change.({:resolve, "b"})
    assert {:ok, "stopping"} = machine(ctx, {:turn, {:state, r}})
    assert {:ok, :reaped} = machine(ctx, {:reaped, r.thread_id, r.generation, "worker", 123})

    assert {:ok, %{seq: 5, outcome: "interrupted"}} =
             machine(ctx, {:turn, {:settle, r, "interrupted", :release}})
  end

  defp inbox(c, owner \\ "owner") do
    s = %{home: c.context.home, owner: owner, executor_id: c.context.executor_id, device: "mac"}
    assert {:ok, %{entries: entries}} = Repo.coding({:inbox, s, nil, 50}, server: c.repo)
    entries
  end

  test "vendor expiry creates a separate sign-in notice, while Forget withdraws every result",
       ctx do
    assert {:ok, {:new, r}} = machine(ctx, {:turn, {:begin, ctx.claim}})
    r = Map.put(r, :failure, "authentication_required")
    assert {:ok, _} = machine(ctx, {:turn, {:settle, r, "failed", :release}})
    assert {:ok, 2} = Sync.flush(ctx.context, server: ctx.repo)
    assert [auth] = inbox(ctx)
    assert auth.kind == "login" and auth.subject == "login.codex" and auth.unread == 1
    assert auth.task_id == "task" and auth.turn_id == ctx.claim.turn_id
    refute inspect(auth) =~ "authentication_required"
    assert {:ok, :forgotten} = machine(ctx, {:catalog, {:forget, ctx.claim, "task", 2}})
    # What the home keeps of the session's work goes too.
    home = Map.merge(ctx.context, %{owner: "owner", opts: []})
    assert {:ok, 1} = Sync.flush(home, server: ctx.repo)
    assert [] = inbox(ctx)
  end

  test "a change names its session's agent, and when its question came or its turn ended", ctx do
    source = ctx.claim |> Map.take([:home, :owner]) |> Map.put(:vendor, "claude")
    source = Map.merge(source, %{account_id: "account", generation: "profile"})
    assert {:ok, :active} = machine(ctx, {:catalog, {:activate, source}})
    assert {:ok, {:new, r}} = machine(ctx, {:turn, {:begin, %{ctx.claim | agent: "claude"}}})
    assert {:ok, :dispatching} = machine(ctx, {:dispatch, r.thread_id, r.generation, "w", 123})
    change = fn op -> machine(ctx, {:turn, {:transition, r, op}}) end
    assert {:ok, :running} = change.({:bound, "native", nil, nil, %{}})
    assert {:ok, _} = change.({:question, "a", "digest1", "w"})
    assert {:ok, :reaped} = machine(ctx, {:reaped, r.thread_id, r.generation, "w", 123})
    r = Map.put(r, :failure, "authentication_required")
    assert {:ok, _} = machine(ctx, {:turn, {:settle, r, "failed", :release}})
    assert {:ok, events} = machine(ctx, {:journal, {:pending, ctx.claim.home}})
    said = Map.new(events, &{&1.kind, {&1.agent, &1.at}})

    sql = """
    SELECT (SELECT opened_at FROM coding_questions WHERE decision_id='a'),
      (SELECT ended_at FROM coding_turns WHERE turn_id='turn')
    """

    assert [[asked, ended]] = stored(ctx, sql)
    assert %{"request" => {"claude", ^asked}, "result" => {"claude", ^ended}} = said
    assert {"claude", missing} = said["login"]
    assert missing >= ended
  end

  defp stored(ctx, sql) do
    {:ok, conn} = Sqlite3.open(:sys.get_state(ctx.store).path, mode: :readonly)

    try do
      {:ok, rows} = StoreSql.query_all(conn, sql, [])
      rows
    after
      :ok = Sqlite3.close(conn)
    end
  end

  test "requested and confirmed models stay separate and resume keeps the last real model", ctx do
    claim = Map.put(ctx.claim, :model, "alias")
    assert {:ok, {:new, r}} = machine(ctx, {:turn, {:begin, claim}})

    assert {:ok, %{selected_model: "alias", effective_model: nil, model_state: "pending"}} =
             machine(ctx, {:catalog, {:open, claim, claim.task_id}})

    assert {:ok, :dispatching} =
             machine(ctx, {:dispatch, r.thread_id, r.generation, "worker", 123})

    assert {:ok, :running} =
             machine(ctx, {:turn, {:transition, r, {:bound, "native", nil, nil, %{}}}})

    assert {:ok, :observed} =
             machine(ctx, {:turn, {:transition, r, {:observed, "native-turn", "resolved-model"}}})

    assert {:ok, :reaped} = machine(ctx, {:reaped, r.thread_id, r.generation, "worker", 123})
    assert {:ok, _} = machine(ctx, {:turn, {:settle, r, "completed", :release}})

    assert {:ok,
            %{
              selected_model: "alias",
              effective_model: "resolved-model",
              model_state: "confirmed",
              model: "resolved-model"
            }} =
             machine(ctx, {:catalog, {:open, claim, claim.task_id}})
  end

  # The answer to a card can change what a turn runs with, as the yes to a plan does.
  test "a session keeps the permissions its owner's answer left it with", ctx do
    assert {:ok, {:new, r}} = machine(ctx, {:turn, {:begin, ctx.claim}})
    assert {:ok, :dispatching} = machine(ctx, {:dispatch, r.thread_id, r.generation, "w", 123})
    change = fn op -> machine(ctx, {:turn, {:transition, r, op}}) end
    plan = %{"mode" => "plan", "sandbox" => "workspace-write", "approval" => "on-request"}
    assert {:ok, :running} = change.({:bound, "native", nil, nil, plan})
    opened = fn -> elem(machine(ctx, {:catalog, {:open, ctx.claim, "task"}}), 1) end
    assert %{effective: ^plan, mode: "workspace-write", revision: rev} = opened.()

    s = %{home: ctx.claim.home, owner: "owner"}
    assert {:ok, %{change_cursor: cursor}} = machine(ctx, {:catalog, {:list, s, %{}}})
    now = %{plan | "mode" => "default", "sandbox" => "read-only"}
    assert {:ok, :permitted} = change.({:permitted, now})
    # An app is told that the session changed, and what its owner sends next is not out of date.
    assert %{effective: ^now, mode: "read-only", revision: ^rev} = opened.()
    sql = "SELECT effective_policy FROM coding_turns WHERE turn_id='turn'"
    assert [[said]] = stored(ctx, sql)
    assert Jason.decode!(said) == now
    changes = machine(ctx, {:catalog, {:changes, s, cursor, 50}})
    assert {:ok, %{rows: [%{task_id: "task"}]}} = changes

    for bad <- [%{"mode" => self()}, %{"sandbox" => ["read-only"]}, %{"sandbox" => %{}}],
        do: assert({:error, _} = change.({:permitted, bad}))

    assert {:ok, :reaped} = machine(ctx, {:reaped, r.thread_id, r.generation, "w", 123})
    assert {:ok, _} = machine(ctx, {:turn, {:settle, r, "completed", :release}})
    # A turn that ended is changed no more.
    assert {:error, _} = change.({:permitted, plan})
    assert %{effective: ^now} = opened.()
  end

  # A list shows the last turn's model until then, so it is told.
  test "a list learns the model a turn runs as soon as its CLI names it", ctx do
    s = %{home: ctx.claim.home, owner: "owner"}
    assert {:ok, {:new, r}} = machine(ctx, {:turn, {:begin, Map.put(ctx.claim, :model, "alias")}})

    assert {:ok, :dispatching} =
             machine(ctx, {:dispatch, r.thread_id, r.generation, "worker", 123})

    bound = {:bound, "native", nil, nil, %{}}
    assert {:ok, :running} = machine(ctx, {:turn, {:transition, r, bound}})

    assert {:ok, %{rows: [row], change_cursor: cursor}} =
             machine(ctx, {:catalog, {:list, s, %{}}})

    assert %{model_state: "pending"} = row

    observed = {:turn, {:transition, r, {:observed, "native-turn", nil}}}
    assert {:ok, :observed} = machine(ctx, observed)
    assert {:ok, %{rows: []}} = machine(ctx, {:catalog, {:changes, s, cursor, 50}})

    observed = {:turn, {:transition, r, {:observed, "native-turn", "resolved-model"}}}
    assert {:ok, :observed} = machine(ctx, observed)
    assert {:ok, %{rows: [named]}} = machine(ctx, {:catalog, {:changes, s, cursor, 50}})
    assert %{model_state: "confirmed", effective_model: "resolved-model"} = named
    # Starting work changes no revision: Stop names the one the owner saw.
    assert named.revision == row.revision
  end

  test "rediscovering the worker's own transcript cannot change a decision or the session's revision",
       ctx do
    c = ctx.claim
    {:ok, {:new, r}} = machine(ctx, {:turn, {:begin, c}})
    {:ok, :dispatching} = machine(ctx, {:dispatch, r.thread_id, r.generation, "worker", 123})

    {:ok, :running} =
      machine(ctx, {:turn, {:transition, r, {:bound, "native", "selected", "openai", %{}}}})

    {:ok, :observed} =
      machine(ctx, {:turn, {:transition, r, {:observed, "owned-turn", "confirmed"}}})

    source = Map.merge(c, %{vendor: c.agent, generation: c.profile})

    entry = %{
      native_id: "native",
      holder: "unknown",
      native_turn: "owned-turn",
      updated_at: 100,
      source_path: "rollout",
      model: "alias-from-file",
      source: "cli",
      cwd: c.cwd,
      root: c.cwd,
      folder_id: c.folder_id,
      title: "Vendor title"
    }

    open = fn -> machine(ctx, {:catalog, {:open, source, c.task_id}}) end
    assert {:ok, %{revision: rev}} = open.()
    # Its title is the one thing of it the row shows, at the same revision.
    assert {:ok, 1} = machine(ctx, {:catalog, {:delta, source, [entry]}})

    assert {:ok,
            %{
              title: "Vendor title",
              holder: "managed",
              model: "confirmed",
              revision: ^rev,
              source_path: "rollout"
            }} = open.()

    {:ok, :reaped} = machine(ctx, {:reaped, r.thread_id, r.generation, "worker", 123})
    {:ok, _} = machine(ctx, {:turn, {:settle, r, "completed", :release}})
    assert {:ok, %{revision: completed}} = open.()
    assert {:ok, 0} = machine(ctx, {:catalog, {:delta, source, [%{entry | updated_at: 102}]}})
    assert {:ok, %{holder: "idle", revision: ^completed, model: "confirmed"}} = open.()
    other = %{entry | holder: "external", native_turn: "terminal-turn", updated_at: 103}
    assert {:ok, 1} = machine(ctx, {:catalog, {:delta, source, [other]}})
    assert {:ok, %{holder: "external", revision: external} = state} = open.()

    assert {:ok, %{turns: [outside, managed]}} =
             machine(ctx, {:catalog, {:details, state, nil, 10}})

    assert managed.source == "code" and managed.status == "completed"
    assert outside.source == "cli" and outside.intent == "external"
    assert outside.previous_ref == managed.turn_ref and is_binary(managed.turn_ref)
    refute inspect([managed, outside]) =~ "owned-turn"
    assert external > completed
  end

  # One turn of the session `claim` names, which its CLI calls `native`.
  defp native_turn(ctx, claim, native, model) do
    assert {:ok, {:new, r}} = machine(ctx, {:turn, {:begin, claim}})
    generation = r.generation
    assert {:ok, :dispatching} = machine(ctx, {:dispatch, r.thread_id, generation, "worker", 123})
    change = &machine(ctx, {:turn, {:transition, r, &1}})
    assert {:ok, :running} = change.({:bound, "native", nil, nil, %{}})
    assert {:ok, :observed} = change.({:observed, native, model})
    r
  end

  defp settled(ctx, r, outcome) do
    assert {:ok, :reaped} = machine(ctx, {:reaped, r.thread_id, r.generation, "worker", 123})
    assert {:ok, _} = machine(ctx, {:turn, {:settle, r, outcome, :release}})
  end

  # Claude Code's history has no turn for a session that it shortened.
  test "a turn that history has no name for says its model, and leaves the place history was read to",
       ctx do
    r = native_turn(ctx, ctx.claim, "native-turn", "first-model")
    settled(ctx, r, "completed")
    place = "SELECT cursor FROM coding_threads"
    assert [[at]] = stored(ctx, place)
    assert is_binary(at)
    assert {:ok, %{revision: rev}} = machine(ctx, {:catalog, {:open, ctx.claim, r.task_id}})

    claim = Map.merge(ctx.claim, %{action: "compact", turn_id: "shorter", expected_rev: rev})
    claim = Map.merge(claim, %{request_id: "shorter", digest: "shorter"})
    r = native_turn(ctx, claim, nil, "resolved-model")
    assert [[^at]] = stored(ctx, place)

    turns = "SELECT intent,native_turn,observed_model FROM coding_turns ORDER BY seq"
    assert [_start, ["compact", nil, "resolved-model"]] = stored(ctx, turns)
    settled(ctx, r, "completed")
    assert {:ok, %{model: "resolved-model"}} = machine(ctx, {:catalog, {:open, claim, r.task_id}})

    # It can name no model either, as where it says nothing of one.
    unnamed = {:transition, r, {:observed, nil, nil}}
    assert {:error, :wrong_turn} = machine(ctx, {:turn, unnamed})
  end

  test "turn history reads newest first, and a turn that ends later is on its first page", ctx do
    details = fn before, limit ->
      page = {:details, %{task_id: "task", revision: 1}, before, limit}
      assert {:ok, %{turns: turns}} = machine(ctx, {:catalog, page})
      Enum.map(turns, &{&1.seq, &1.status})
    end

    settled(ctx, native_turn(ctx, ctx.claim, "one", nil), "completed")
    source = Map.merge(ctx.claim, %{vendor: "codex", generation: "profile"})
    assert {:ok, %{revision: rev}} = machine(ctx, {:catalog, {:open, source, "task"}})
    next = %{turn_id: "turn2", request_id: "req2", generation: "lease_2", expected_rev: rev}

    second =
      native_turn(ctx, Map.merge(ctx.claim, Map.put(next, :action, "continue")), "two", nil)

    # A turn that runs has no entry yet.
    assert details.(nil, 10) == [{1, "completed"}]
    settled(ctx, second, "failed")
    assert details.(nil, 10) == [{2, "failed"}, {1, "completed"}]
    assert details.(nil, 1) == [{2, "failed"}]
    assert details.(2, 10) == [{1, "completed"}]
    assert details.(1, 10) == []
  end

  test "a page's turns say what this computer knows of each, in the page's order", ctx do
    ref = &Segments.reference("task", &1)
    task = %{task_id: "task", agent: "codex"}

    turns = fn asked ->
      asked = for {native, model} <- asked, do: %{turn_ref: ref.(native), model: model}
      assert {:ok, turns} = machine(ctx, {:catalog, {:turns, task, asked}})
      turns
    end

    labels = %{"orchard-large" => "Orchard Large", "orchard-small" => "Orchard Small"}
    assert {:ok, _} = machine(ctx, {:catalog, {:model_labels, "codex", labels}})
    running = native_turn(ctx, ctx.claim, "one", "orchard-large")

    # A running turn has begun and has no outcome; of a turn outside Fermix
    # that no scan saw, only the transcript's own model is known.
    assert [unseen, silent, began] =
             turns.([{"none", "orchard-small"}, {"nobody", nil}, {"one", "orchard-small"}])

    unknown = %{status: nil, failure: nil, started_at: nil, ended_at: nil}
    assert unseen == Map.merge(unknown, %{turn_ref: ref.("none"), model_label: "Orchard Small"})
    assert silent == Map.merge(unknown, %{turn_ref: ref.("nobody"), model_label: nil})
    one = ref.("one")

    assert %{turn_ref: ^one, model_label: "Orchard Large", status: nil, ended_at: nil} = began
    assert is_integer(began.started_at) and began.failure == nil

    settled(ctx, Map.put(running, :failure, "signed_out"), "failed")

    assert {:ok, %{turns: [entry]}} =
             machine(ctx, {:catalog, {:details, Map.put(task, :revision, 1), nil, 10}})

    assert [ended] = turns.([{"one", nil}])
    assert ended.status == "failed" and ended.failure == "signed_out"
    shared = [:turn_ref, :status, :failure, :started_at, :ended_at]
    assert Map.take(ended, shared) == Map.take(entry, shared)
    assert ended.model_label == entry.observed_model_label
    assert turns.([]) == []
  end

  @session "5f0c1d2e-3a4b-4c5d-8e6f-7a8b9c0d1e2f"
  @prompt "6a7b8c9d-0e1f-4a2b-9c3d-4e5f6a7b8c9d"

  # They are the owner's own words, so a store nothing is steered in any more
  # drops them as one that is at work does.
  test "the words of a steer no agent read are shown and kept for thirty days", ctx do
    r = native_turn(ctx, ctx.claim, "one", nil)
    settled(ctx, Map.put(r, :unread, ["And the baskets"]), "interrupted")

    ended = fn ago ->
      {:ok, conn} = Sqlite3.open(:sys.get_state(ctx.store).path)
      sql = "UPDATE coding_turns SET ended_at=unixepoch()-#{ago * 86_400};"
      :ok = Sqlite3.execute(conn, "PRAGMA busy_timeout=5000; " <> sql)
      :ok = Sqlite3.close(conn)
      asked = [%{turn_ref: Segments.reference("task", "one"), model: nil}]
      task = %{task_id: "task", agent: "codex"}
      assert {:ok, [turn]} = machine(ctx, {:catalog, {:turns, task, asked}})
      turn[:unread]
    end

    kept = "SELECT unread IS NULL FROM coding_turns"
    assert [%{text: "And the baskets"}] = ended.(29)
    assert {:ok, 0} = machine(ctx, {:turn, :recover})
    assert stored(ctx, kept) == [[0]]
    assert ended.(31) == nil
    assert {:ok, 0} = machine(ctx, {:turn, :recover})
    assert stored(ctx, kept) == [[1]]
  end

  defp claude_turn(ctx) do
    c = %{ctx.claim | agent: "claude"}

    source = %{
      home: c.home,
      owner: "owner",
      vendor: "claude",
      account_id: "account",
      generation: "profile"
    }

    {:ok, :active} = machine(ctx, {:catalog, {:activate, source}})
    {:ok, {:new, r}} = machine(ctx, {:turn, {:begin, c}})
    {:ok, :dispatching} = machine(ctx, {:dispatch, r.thread_id, r.generation, "worker", 123})
    bound = {:bound, @session, "selected", "anthropic", %{}}
    {:ok, :running} = machine(ctx, {:turn, {:transition, r, bound}})
    {:ok, :observed} = machine(ctx, {:turn, {:transition, r, {:observed, @prompt, "confirmed"}}})
    {:ok, :reaped} = machine(ctx, {:reaped, r.thread_id, r.generation, "worker", 123})
    {:ok, _} = machine(ctx, {:turn, {:settle, r, "completed", :release}})
    {source, fn -> machine(ctx, {:catalog, {:open, source, c.task_id}}) end}
  end

  # Claude Code writes Fermix's picture before the words, then more output
  # than either header window holds, so a rescan cannot read the prompt.
  defp claude_transcript(ctx, at) do
    path = Path.join(ctx.root, @session <> ".jsonl")
    row = &Jason.encode!(Map.merge(%{sessionId: @session, cwd: ctx.root}, &1))
    data = String.duplicate("A", 100_000)
    picture = %{type: "image", source: %{type: "base64", media_type: "image/png", data: data}}
    words = %{type: "text", text: "Round the tip"}
    said = &%{role: "assistant", model: "claude-test", content: [%{type: "text", text: &1}]}

    rows = [
      row.(%{type: "queue-operation"}),
      row.(%{type: "user", uuid: @prompt, message: %{role: "user", content: [picture, words]}}),
      row.(%{type: "assistant", uuid: "reply-1", message: said.(String.duplicate("b", 70_000))}),
      row.(%{type: "assistant", uuid: "reply-2", message: said.("Done")})
    ]

    File.write!(path, Enum.map(rows, &[&1, "\n"]))
    File.touch!(path, at)
    path
  end

  defp can_continue?({:ok, %{allowed_actions: actions}}), do: "turn" in actions

  test "a Claude session Fermix drove takes its next turn after a rescan that cannot read its prompt",
       ctx do
    began = System.os_time(:second)
    {source, open} = claude_turn(ctx)
    assert {:ok, %{holder: "idle", revision: ended}} = open.()
    path = claude_transcript(ctx, began)
    assert {:ok, %{native_turn: nil}} = ClaudeTranscript.header(path)
    scan = &ClaudeSource.entry(path, source, &1, [])

    # What Fermix's own process wrote as it ended moves nothing.
    assert {:ok, released} = scan.([%{"sessionId" => @session, "status" => "stopped"}])
    assert {:ok, 0} = machine(ctx, {:catalog, {:page, source, [released], nil, :complete}})
    assert {:ok, %{holder: "idle", revision: ^ended} = task} = state = open.()
    assert can_continue?(state)

    assert {:ok, %{turns: [%{intent: "start"}]}} =
             machine(ctx, {:catalog, {:details, task, nil, 10}})

    # A terminal that opens the session has it, at its prompt or at work there.
    terminal = &[%{"sessionId" => @session, "pid" => 9, "status" => &1}]
    assert {:ok, quiet} = scan.(terminal.("idle"))
    assert {:ok, 1} = machine(ctx, {:catalog, {:page, source, [quiet], nil, :complete}})
    assert {:ok, %{holder: "external"}} = state = open.()
    refute can_continue?(state)

    assert {:ok, busy} = scan.(terminal.("busy"))
    assert {:ok, 1} = machine(ctx, {:catalog, {:page, source, [busy], nil, :complete}})
    assert {:ok, %{holder: "external"}} = state = open.()
    refute can_continue?(state)
  end

  test "a passive notice leaves a driven Claude session unverified until a rescan sees no process",
       ctx do
    {source, open} = claude_turn(ctx)
    # Well after Fermix's process left it.
    later = System.os_time(:second) + 3600

    seen = %{
      native_id: @session,
      updated_at: later,
      source_path: Path.join(ctx.root, @session <> ".jsonl"),
      source: "automation",
      cwd: ctx.root,
      root: ctx.root,
      folder_id: "folder"
    }

    assert {:ok, 1} = machine(ctx, {:catalog, {:delta, source, [seen]}})
    assert {:ok, %{holder: "unknown", restriction: "verification_required"}} = state = open.()
    refute can_continue?(state)
    assert {:ok, %{revision: unverified}} = state

    verified = Map.merge(seen, %{native_turn: @prompt, holder: "idle", updated_at: later + 1})
    assert {:ok, 1} = machine(ctx, {:catalog, {:page, source, [verified], nil, :complete}})
    assert {:ok, %{holder: "idle", revision: revision}} = state = open.()
    assert can_continue?(state) and revision > unverified
  end

  test "a crash before comparing settings leaves an admission check on the machine", ctx do
    before_launch = %{ctx.root => %{}}

    claim =
      Map.merge(ctx.claim, %{
        vendor_config: before_launch,
        fingerprint: Protocol.digest(before_launch)
      })

    assert {:ok, {:new, r}} = machine(ctx, {:turn, {:begin, claim}})

    assert {:ok, :dispatching} =
             machine(ctx, {:dispatch, r.thread_id, r.generation, "worker", 132})

    File.write!(Path.join(ctx.root, ".mcp.json"), "{}")
    assert {:ok, 1} = machine(ctx, {:turn, :recover})
    prove(ctx, 132, {:error, :esrch})
    assert {:ok, %{released: 1}} = machine(ctx, :recheck_fences)

    chat = %{
      ctx.claim
      | source: :one_shot,
        request_id: "delegated",
        holder: "chat",
        generation: "g",
        digest: "new"
    }

    assert {:ok, [physical]} = Workspace.physical_roots([ctx.root])
    # The record alone cannot say what changed: whoever launches next looks.
    assert {:ok, [%{"open" => true}]} = machine(ctx, {:config_review, {:checks, ctx.root}})
    assert {:ok, :changed, [^physical]} = ConfigReview.check(ctx.store, ctx.root)

    assert {:ok, [%{"directory" => ^physical, "open" => false}]} =
             machine(ctx, {:config_review, {:checks, physical}})

    assert {:error, :vendor_config_changed} = machine(ctx, {:reserve, chat})
  end

  test "a real worker dispatches only after a durable receipt, then a dropped ack cannot repeat delivery",
       ctx do
    assert {:ok, {:new, receipt}} = machine(ctx, {:turn, {:begin, ctx.claim}})
    assert receipt.task_id == "task"

    assert {:ok, {:duplicate, ^receipt}} =
             machine(ctx, {:turn, {:begin, %{ctx.claim | holder: "new", turn_id: "other"}}})

    assert {:error, :request_conflict} =
             machine(ctx, {:turn, {:begin, %{ctx.claim | digest: "changed"}}})

    manager = start_supervised!({WorkerManager, name: nil})

    spec = %{
      id: "turn",
      vendor: "codex",
      mode: "interactive",
      source: "code",
      task_id: "task",
      turn_id: "turn",
      program: "/bin/cat",
      argv: [],
      cwd: ctx.root,
      env: %{},
      lease: %{holder: "thread", generation: "lease_1", store: ctx.store}
    }

    assert {:ok, stream} = WorkerManager.start(spec, manager)
    ref = stream.ref
    assert :ok = WorkerManager.input(stream, "synthetic prompt\n")
    assert_receive {:command_host_data, ^ref, "synthetic prompt\n"}, 10_000
    WorkerManager.ack(stream)
    assert :ok = WorkerManager.cancel(stream)
    assert_receive {:command_host_exit, ^ref, {:error, :cancelled}}, 10_000
    assert {:ok, change} = machine(ctx, {:turn, {:settle, receipt, "interrupted", :release}})
    assert {:ok, [^change]} = machine(ctx, {:journal, {:pending, ctx.context.home}})
    refute inspect(change) =~ "synthetic prompt"

    assert {:ok, :accepted} =
             Repo.coding({:change, ctx.context.executor_id, change, nil}, server: ctx.repo)

    assert {:ok, :duplicate} =
             Repo.coding({:change, ctx.context.executor_id, change, nil}, server: ctx.repo)

    assert {:ok, 1} = Sync.flush(ctx.context, server: ctx.repo)
    assert {:ok, 0} = Sync.flush(ctx.context, server: ctx.repo)

    assert [%{turn_id: "turn", kind: "result", status: "stopped"}] = inbox(ctx)
    assert [] = inbox(ctx, "other")

    assert {:error, :already_terminal} =
             machine(ctx, {:turn, {:settle, receipt, "completed", :release}})
  end

  test "boot settles every interrupted turn it can when one of them cannot settle", ctx do
    assert {:ok, {:new, r}} = machine(ctx, {:turn, {:begin, ctx.claim}})

    assert {:ok, :dispatching} =
             machine(ctx, {:dispatch, r.thread_id, r.generation, "worker", 222})

    # A second receipt names the same turn under a holder with no
    # reservation, so it can never settle.
    ghost = """
    INSERT INTO coding_requests(home,actor,request_id,digest,action,expected_rev,holder,
      task_id,turn_id,generation,phase,created_at)
    VALUES('#{ctx.context.home}','phone','ghost','d','start',0,'ghost','task','turn','g0',
      'dispatching',0)
    """

    {:ok, conn} = Sqlite3.open(:sys.get_state(ctx.store).path)

    try do
      :ok = Sqlite3.execute(conn, "PRAGMA busy_timeout=5000;")
      :ok = Sqlite3.execute(conn, ghost)
    after
      :ok = Sqlite3.close(conn)
    end

    log = capture_log(fn -> assert {:ok, 1} = machine(ctx, {:turn, :recover}) end)
    assert log =~ "could not settle interrupted request ghost"
    assert {:ok, "unknown"} = machine(ctx, {:turn, {:state, r}})
  end

  test "restart never replays dispatch and fences work whose exit is unproven", ctx do
    assert {:ok, {:new, r}} = machine(ctx, {:turn, {:begin, ctx.claim}})

    assert {:ok, :dispatching} =
             machine(ctx, {:dispatch, r.thread_id, r.generation, "worker_1", 222})

    assert {:ok, "dispatching"} = machine(ctx, {:turn, {:state, r}})
    assert {:ok, 1} = machine(ctx, {:turn, :recover})
    assert {:ok, 0} = machine(ctx, {:turn, :recover})
    assert {:ok, "unknown"} = machine(ctx, {:turn, {:state, r}})
    assert {:ok, [%{outcome: "unknown"}]} = machine(ctx, {:journal, {:pending, ctx.context.home}})

    other = %{
      ctx.claim
      | holder: "writer2",
        task_id: "task2",
        turn_id: "next",
        request_id: "next",
        limit: 2
    }

    # Only the session itself waits for that proof.
    again = %{ctx.claim | request_id: "again", digest: "again"}
    assert {:error, :holder_busy} = machine(ctx, {:reserve, again})
    assert {:ok, {:new, _}} = machine(ctx, {:turn, {:begin, other}})
    assert {:ok, {:duplicate, ^r}} = machine(ctx, {:turn, {:begin, ctx.claim}})
  end

  test "a cold restart confirms a writer is gone without inferring the outcome or signaling an old PID",
       c do
    assert {:ok, {:new, r}} = machine(c, {:turn, {:begin, c.claim}})

    assert {:ok, :dispatching} =
             machine(c, {:dispatch, r.thread_id, r.generation, "previous", 222})

    assert {:ok, 1} = machine(c, {:turn, :recover})

    next = %{
      c.claim
      | holder: "new_thread",
        task_id: "next_task",
        turn_id: "next_turn",
        request_id: "req2"
    }

    again = %{c.claim | request_id: "again", digest: "again"}

    for proof <- [:ok, {:error, :eperm}] do
      prove(c, 222, proof)
      assert {:ok, %{released: 0, held: 1}} = machine(c, :recheck_fences)
      assert_received {:probe, 222}
      assert {:error, :holder_busy} = machine(c, {:reserve, again})
      assert {:error, :code_capacity_full} = machine(c, {:turn, {:begin, next}})
    end

    prove(c, 222, {:error, :esrch})
    assert {:ok, %{released: 1, held: 0}} = machine(c, :recheck_fences)
    assert_received {:probe, 222}
    assert {:ok, %{released: 0, held: 0}} = machine(c, :recheck_fences)
    refute_received {:probe, 222}, "checked twice"

    assert {:ok, "unknown"} = machine(c, {:turn, {:state, r}})
    assert {:ok, [%{outcome: "unknown"}]} = machine(c, {:journal, {:pending, c.claim.home}})
    assert {:ok, {:new, _}} = machine(c, {:turn, {:begin, next}})

    # A late exit for the freed lease is confirmed and changes nothing.
    assert {:ok, :released} = machine(c, {:reaped, r.thread_id, r.generation, "previous", 222})
    assert {:ok, "unknown"} = machine(c, {:turn, {:state, r}})
    third = %{next | holder: "third", task_id: "third", turn_id: "third", request_id: "req3"}
    assert {:error, :code_capacity_full} = machine(c, {:turn, {:begin, third}})
  end

  # No owner is left after a crash, so the store itself tells the apps.
  test "a session whose lost turn is proven gone can continue, its last result still unknown",
       c do
    registry = :"code_freed_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    {:ok, _} = Registry.register(registry, {:index, c.context.home, "owner"}, :watch)
    :sys.replace_state(c.store, &%{&1 | registry: registry})
    s = %{home: c.claim.home, owner: "owner"}
    open = fn -> machine(c, {:catalog, {:open, s, "task"}}) end

    assert {:ok, {:new, r}} = machine(c, {:turn, {:begin, c.claim}})
    assert {:ok, :dispatching} = machine(c, {:dispatch, r.thread_id, r.generation, "lost", 222})
    bound = {:bound, "session", "model", nil, %{}}
    assert {:ok, :running} = machine(c, {:turn, {:transition, r, bound}})
    assert {:ok, 1} = machine(c, {:turn, :recover})
    prove(c, 222, :ok)
    assert {:ok, %{held: 1}} = machine(c, :recheck_fences)

    assert {:ok, %{restriction: "outcome_unknown", holder: "unknown"} = held} = open.()
    assert held.allowed_actions == ~w(open history)
    assert held.failure == "worker_lost"
    refute_received {:coding_activity, _, "task", _}

    prove(c, 222, {:error, :esrch})
    assert {:ok, %{released: 1}} = machine(c, :recheck_fences)
    assert_received {:coding_activity, _, "task", :unknown}
    assert {:ok, %{restriction: nil, holder: "idle", last_result: "unknown"} = free} = open.()
    assert free.failure == "worker_lost"
    assert can_continue?({:ok, free}) and "fork" in free.allowed_actions
    assert free.revision > held.revision

    next = %{action: "continue", turn_id: "turn2", request_id: "req2", generation: "lease_2"}
    next = Map.merge(c.claim, Map.put(next, :expected_rev, free.revision))
    assert {:ok, {:new, _}} = machine(c, {:turn, {:begin, next}})
  end

  # Its lost process is gone, so a later write by another app leaves only who
  # holds the session now to be checked, whatever its last turn came to.
  test "a freed session another app writes asks who holds it, not what became of its lost turn",
       c do
    assert {:ok, {:new, r}} = machine(c, {:turn, {:begin, c.claim}})
    assert {:ok, :dispatching} = machine(c, {:dispatch, r.thread_id, r.generation, "lost", 222})
    bound = {:bound, "session", "model", nil, %{}}
    assert {:ok, :running} = machine(c, {:turn, {:transition, r, bound}})
    assert {:ok, 1} = machine(c, {:turn, :recover})
    prove(c, 222, {:error, :esrch})
    assert {:ok, %{released: 1}} = machine(c, :recheck_fences)

    later = System.os_time(:second) + 600

    row = %{
      native_id: "session",
      native_turn: nil,
      title: nil,
      prompt_title: nil,
      generated: false,
      cwd: c.root,
      root: c.root,
      agent: "codex",
      source: "cli",
      model: "model",
      holder: nil,
      updated_at: later,
      written_at: later,
      project_id: "project",
      folder_id: "folder",
      archived: false
    }

    s = %{home: c.claim.home, owner: "owner"}
    source = Map.merge(s, %{vendor: "codex", account_id: "account", generation: "profile"})
    assert {:ok, _} = machine(c, {:catalog, {:delta, source, [row]}})
    assert {:ok, task} = machine(c, {:catalog, {:open, s, "task"}})
    assert %{holder: "unknown", last_result: "unknown"} = task
    assert task.restriction == "verification_required"
    assert "options" in task.allowed_actions
  end

  # A dispatched turn whose engine died under it, in a folder with `settings`
  # as its startup files stood. Its process, group 222, still runs.
  defp lost_mid_turn(c, settings, folder \\ %{}) do
    ours = %{vendor_config: settings, fingerprint: Protocol.digest(settings)}
    claim = c.claim |> Map.merge(ours) |> Map.merge(folder)
    assert {:ok, {:new, r}} = machine(c, {:turn, {:begin, claim}})
    assert {:ok, :dispatching} = machine(c, {:dispatch, r.thread_id, r.generation, "lost", 222})
    bound = {:bound, "session", "model", nil, %{}}
    assert {:ok, :running} = machine(c, {:turn, {:transition, r, bound}})
    assert {:ok, 1} = machine(c, {:turn, :recover})
    registry = :"code_lost_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    {:ok, _} = Registry.register(registry, {:index, c.context.home, "owner"}, :watch)

    %{
      home: c.claim.home,
      owner: "owner",
      executor_id: c.context.executor_id,
      store: c.store,
      opts: [registry: registry]
    }
  end

  defp lost_row(c, s) do
    assert {:ok, row} = machine(c, {:catalog, {:open, s, "task"}})
    Map.take(row, [:configuration_pending, :restriction, :allowed_actions])
  end

  # Nobody has looked at the settings of a turn that got lost, so its session
  # asks for no review of a change that may not be there.
  test "a lost turn that left its settings alone is free once its process is gone", c do
    s = lost_mid_turn(c, %{c.root => %{}})

    held = %{
      configuration_pending: false,
      restriction: "outcome_unknown",
      allowed_actions: ~w(open history)
    }

    assert held == lost_row(c, s)
    # Its process may still run, which keeps no one else out while the files
    # are as they were, and is not compared yet.
    assert {:ok, :clear, []} = ConfigReview.check(c.store, c.root)
    assert {:ok, [%{"open" => true}]} = machine(c, {:config_review, {:checks, c.root}})

    prove(c, 222, {:error, :esrch})
    assert {:ok, %{released: 1}} = machine(c, :recheck_fences)
    assert %{configuration_pending: false, restriction: nil} = free = lost_row(c, s)
    assert "turn" in free.allowed_actions
    assert {:ok, :clear, []} = ConfigReview.check(c.store, c.root)
    assert {:ok, []} = machine(c, {:config_review, {:checks, c.root}})
    refute_received {:coding_index, _}
  end

  test "the next launch after a lost turn finds the settings it changed, and every app hears",
       c do
    s = lost_mid_turn(c, %{c.root => %{}})
    File.write!(Path.join(c.root, ".mcp.json"), "{}")
    prove(c, 222, {:error, :esrch})
    assert {:ok, %{released: 1}} = machine(c, :recheck_fences)
    refute lost_row(c, s).configuration_pending
    assert {:error, :vendor_config_changed} = ConfigReview.before_launch(s, c.root)
    id = s.executor_id
    assert_received {:coding_index, ^id}

    waiting = %{
      configuration_pending: true,
      restriction: "vendor_config_changed",
      allowed_actions: ~w(open history configuration)
    }

    assert waiting == lost_row(c, s)

    # Found once: the next one is refused with nothing new to tell.
    assert {:error, :vendor_config_changed} = ConfigReview.before_launch(s, c.root)
    refute_received {:coding_index, _}
  end

  # What the process writes until it is gone is its own, whether or not its
  # session is still listed.
  for {how, forget?} <- [{"stays listed", false}, {"was forgotten", true}] do
    test "a lost turn whose session #{how} is compared only once its process is gone", c do
      s = lost_mid_turn(c, %{c.root => %{}})
      if unquote(forget?), do: forgotten(c, s)
      assert {:ok, [physical]} = Workspace.physical_roots([c.root])
      assert {:ok, :clear, []} = ConfigReview.check(c.store, c.root)
      File.write!(Path.join(c.root, ".mcp.json"), "{}")
      # What it has made of them so far keeps a launch out already.
      assert {:ok, :changed, []} = ConfigReview.check(c.store, c.root)
      prove(c, 222, {:error, :esrch})
      assert {:ok, %{released: 1}} = machine(c, :recheck_fences)
      assert {:ok, :changed, [^physical]} = ConfigReview.check(c.store, c.root)
    end
  end

  defp forgotten(c, s) do
    assert {:ok, %{revision: rev}} = machine(c, {:catalog, {:open, s, "task"}})
    assert {:ok, :forgotten} = machine(c, {:catalog, {:forget, s, "task", rev}})
  end

  # A file that leads out of the turn's own folder can change unseen, even
  # when the next launch's folder holds both.
  test "a lost turn's settings are read as its own folder holds them, whoever launches next", c do
    File.mkdir_p!(Path.join(c.root, "web"))
    assert {:ok, [web]} = Workspace.physical_roots([Path.join(c.root, "web")])
    own = Path.join(web, ".mcp.json")
    File.write!(own, "{}")
    assert {:ok, settings} = VendorConfig.project(web, web)
    folder = %{folder_id: "web", project_id: "project", cwd: web}
    source = %{home: c.claim.home, owner: "owner", vendor: "codex", account_id: "account"}
    source = Map.put(source, :generation, "profile")
    assert {:ok, [_]} = machine(c, {:catalog, {:folders, source, [folder]}})
    assert {:ok, :approved} = machine(c, {:catalog, {:grant, source, "web", 1}})
    s = lost_mid_turn(c, settings, %{folder_id: "web", roots: [web], cwd: web})
    shared = Path.join(Path.dirname(web), "shared.json")
    File.rename!(own, shared)
    File.ln_s!(shared, own)
    prove(c, 222, {:error, :esrch})
    assert {:ok, %{released: 1}} = machine(c, :recheck_fences)
    assert {:error, :vendor_config_changed} = ConfigReview.before_launch(s, c.root)
  end

  test "a launch in a folder inside the lost turn's compares that folder and leaves the rest",
       c do
    web = Path.join(c.root, "web")
    File.mkdir_p!(web)
    s = lost_mid_turn(c, %{c.root => %{}, web => %{}})
    prove(c, 222, {:error, :esrch})
    assert {:ok, %{released: 1}} = machine(c, :recheck_fences)
    assert :ok = ConfigReview.before_launch(s, web)
    assert {:ok, [physical]} = Workspace.physical_roots([c.root])
    assert {:ok, [["turn", ^physical, _]]} = machine(c, {:config_review, {:lost, c.root}})
    refute lost_row(c, s).configuration_pending
  end

  test "settings a lost turn left too large to verify wait for a review", c do
    s = lost_mid_turn(c, %{c.root => %{}})
    File.write!(Path.join(c.root, ".mcp.json"), String.duplicate("x", 300_000))
    prove(c, 222, {:error, :esrch})
    assert {:ok, %{released: 1}} = machine(c, :recheck_fences)
    assert {:error, :vendor_config_changed} = ConfigReview.before_launch(s, c.root)
    assert %{configuration_pending: true} = lost_row(c, s)
  end

  # No process of a turn never dispatched touched the checkout. At a start the
  # engine's own stop ended it; an owner lost while the engine runs never
  # started it.
  for {how, op, failure} <- [
        {"the engine stopped", :recover, "engine_stopped"},
        {"its owner was lost", :abandon, "start_failed"}
      ] do
    test "a turn never dispatched when #{how} says so and holds nothing", c do
      assert {:ok, {:new, r}} = machine(c, {:turn, {:begin, c.claim}})
      op = if unquote(op) == :recover, do: :recover, else: {:abandon, r}
      assert {:ok, _} = machine(c, {:turn, op})
      assert {:ok, "interrupted"} = machine(c, {:turn, {:state, r}})
      s = %{home: c.claim.home, owner: "owner"}
      assert {:ok, %{failure: failure} = task} = machine(c, {:catalog, {:open, s, "task"}})
      assert failure == unquote(failure)
      # The CLI never opened a session, so there is none to be held.
      assert %{last_result: "stopped", restriction: "missing_native_session"} = task
    end
  end

  test "a dispatched turn whose owner was lost says its worker was", c do
    assert {:ok, {:new, r}} = machine(c, {:turn, {:begin, c.claim}})
    assert {:ok, :dispatching} = machine(c, {:dispatch, r.thread_id, r.generation, "lost", 222})
    assert {:ok, {"unknown", _change}} = machine(c, {:turn, {:abandon, r}})
    s = %{home: c.claim.home, owner: "owner"}

    assert {:ok, %{failure: "worker_lost", restriction: "outcome_unknown"}} =
             machine(c, {:catalog, {:open, s, "task"}})
  end

  # The word that frees a session is the release's own, so neither another
  # session's fence nor who proved this one gone leaves it unsaid.
  test "each session is told free as its own process is proven gone, by the check or its worker",
       c do
    registry = :"code_freed_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    {:ok, _} = Registry.register(registry, {:index, c.context.home, "owner"}, :watch)
    :sys.replace_state(c.store, &%{&1 | registry: registry})

    [r1, r2, r3] =
      for {n, group} <- [{"1", 221}, {"2", 222}, {"3", 223}] do
        root = Path.join(c.root, "folder#{n}")
        File.mkdir_p!(root)

        ids = %{
          holder: "thread#{n}",
          task_id: "task#{n}",
          turn_id: "turn#{n}",
          request_id: "r#{n}"
        }

        claim =
          Map.merge(c.claim, Map.merge(ids, %{roots: [root], generation: "lease#{n}", limit: 3}))

        assert {:ok, {:new, r}} = machine(c, {:turn, {:begin, claim}})

        assert {:ok, :dispatching} =
                 machine(c, {:dispatch, r.thread_id, r.generation, "w", group})

        bound = {:bound, "session#{n}", "model", nil, %{}}
        assert {:ok, :running} = machine(c, {:turn, {:transition, r, bound}})
        prove(c, group, :ok)
        r
      end

    # The third ends by itself and stays loaded, so its row is free all along.
    assert {:ok, _} = machine(c, {:turn, {:settle, r3, "completed", :idle}})
    assert {:ok, 2} = machine(c, {:turn, :recover})
    assert {:ok, %{held: 3}} = machine(c, :recheck_fences)

    # The worker confirms the first while the second is still fenced.
    assert {:ok, :freed} = machine(c, {:reaped, r1.thread_id, r1.generation, "w", 221})
    assert_received {:coding_activity, _, "task1", :unknown}
    refute_received {:coding_activity, _, "task2", _}

    prove(c, 222, {:error, :esrch})
    prove(c, 223, {:error, :esrch})
    assert {:ok, %{released: 2, freed: [freed]}} = machine(c, :recheck_fences)
    assert freed == r2.thread_id
    assert_received {:coding_activity, _, "task2", :unknown}
    refute_received {:coding_activity, _, _, _}, "a session is told free that always was"
  end

  # A turn that ended without Fermix knowing how, for the reason `why`, and
  # Codex's own record of how it ended.
  defp lost(c, ended, why \\ "worker_lost") do
    assert {:ok, {:new, r}} = machine(c, {:turn, {:begin, c.claim}})
    assert {:ok, :dispatching} = machine(c, {:dispatch, r.thread_id, r.generation, "lost", 222})

    assert {:ok, :running} =
             machine(c, {:turn, {:transition, r, {:bound, "session", "model", nil, %{}}}})

    assert {:ok, :observed} = machine(c, {:turn, {:transition, r, {:observed, "target", nil}}})
    settled = {:turn, {:settle, Map.put(r, :failure, why), "unknown", :fence}}
    assert {:ok, %{outcome: "unknown"}} = machine(c, settled)
    File.mkdir_p!(Path.join(c.root, "sessions"))
    file = Path.join(c.root, "sessions/rollout-test.jsonl")

    rows = [
      %{type: "session_meta", payload: %{id: "session", cwd: c.root}},
      %{type: "event_msg", payload: %{type: "task_started", turn_id: "target"}},
      %{type: "event_msg", payload: Map.put(ended, :turn_id, "target")}
    ]

    File.write!(file, Enum.map(rows, &[Jason.encode!(&1), "\n"]))

    s = %{
      home: c.claim.home,
      owner: "owner",
      vendor: "codex",
      account_id: "account",
      generation: "profile",
      dir: c.root
    }

    row = %{
      native_id: "session",
      source_path: file,
      cwd: c.root,
      root: c.root,
      folder_id: "folder",
      source: "cli",
      updated_at: 44
    }

    # The turn's own write changes nothing the row shows.
    assert {:ok, 0} = machine(c, {:catalog, {:delta, s, [row]}})
    {r, s}
  end

  # What the session's row says of its last turn: how it ended and why.
  defp ending(c) do
    s = %{home: c.claim.home, owner: "owner"}
    assert {:ok, row} = machine(c, {:catalog, {:open, s, "task"}})
    {row.last_result, row.failure}
  end

  test "native completion can correct an unknown outcome only after its writer is gone", c do
    {r, s} = lost(c, %{type: "task_complete", completed_at: 8})
    assert {:ok, 1} = Sync.flush(c.context, server: c.repo)
    assert [%{status: "unknown"} = before] = inbox(c)
    assert {:ok, 0} = NativeOutcomes.refresh(s, c.store)
    prove(c, 222, {:error, :esrch})
    assert {:ok, %{released: 1}} = machine(c, :recheck_fences)
    assert {:ok, 1} = NativeOutcomes.refresh(s, c.store)
    assert {:ok, 0} = NativeOutcomes.refresh(s, c.store)
    assert {:ok, 1} = Sync.flush(c.context, server: c.repo)
    assert [%{status: "completed"} = finished] = inbox(c)
    assert finished.notice_id == before.notice_id and finished.revision > before.revision
    assert {:ok, "completed"} = machine(c, {:turn, {:state, r}})
    assert {"completed", nil} = ending(c)
  end

  # Codex writes "interrupted" as it is made to end, which says how the turn
  # ended and never why: Fermix's own reason stays, or the page has none.
  test "a lost turn Codex recorded as interrupted keeps the reason it was", c do
    {_r, s} = lost(c, %{type: "turn_aborted", reason: "interrupted", completed_at: 8})
    prove(c, 222, {:error, :esrch})
    assert {:ok, %{released: 1}} = machine(c, :recheck_fences)
    assert {"unknown", "worker_lost"} = ending(c)
    assert {:ok, 1} = NativeOutcomes.refresh(s, c.store)
    assert {"stopped", "worker_lost"} = ending(c)
  end

  # The record proves the stop, so a doubt about the stop is over.
  test "a stop Fermix could not confirm loses that doubt once Codex recorded it", c do
    aborted = %{type: "turn_aborted", reason: "interrupted", completed_at: 8}
    {_r, s} = lost(c, aborted, "stop_unconfirmed")
    prove(c, 222, {:error, :esrch})
    assert {:ok, %{released: 1}} = machine(c, :recheck_fences)
    assert {:ok, 1} = NativeOutcomes.refresh(s, c.store)
    assert {"stopped", nil} = ending(c)
  end

  # The owner of a begun turn dies before its CLI was dispatched: nothing
  # ever wrote the checkout, whatever way the owner ended. A normal exit is
  # the one a begin that timed out and then committed leaves behind.
  for {ending, exit} <- [{"is killed", :kill}, {"exits normally", :normal}] do
    test "an owner that #{ending} before dispatch is interrupted and frees the folder", ctx do
      registry = :"code_owner_loss_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :duplicate, name: registry})
      {:ok, _} = Registry.register(registry, {:index, ctx.context.home, "owner"}, :watch)

      observe = %{
        executor_id: ctx.context.executor_id,
        home: ctx.context.home,
        owner: "owner",
        opts: [registry: registry],
        trace: Telemetry.metadata(ctx.claim),
        attached: nil
      }

      test = self()

      owner =
        spawn(fn ->
          send(
            test,
            {:begun, machine(ctx, {:turn, {:begin, Map.put(ctx.claim, :observe, observe)}})}
          )

          receive do
            :end -> exit(unquote(exit))
          end
        end)

      assert_receive {:begun, {:ok, {:new, r}}}
      send(owner, :end)
      if unquote(exit) == :kill, do: Process.exit(owner, :kill)
      assert_receive {:coding_activity, _, "task", :interrupted}
      assert {:ok, "interrupted"} = machine(ctx, {:turn, {:state, r}})
      assert {:ok, []} = machine(ctx, :fences)

      next = %{ctx.claim | holder: "next", task_id: "next", turn_id: "next", request_id: "next"}
      assert {:ok, {:new, _}} = machine(ctx, {:turn, {:begin, next}})
    end
  end

  # No owner is left to flush the journal, and a home on this computer
  # holds no standing watch for an activity to wake.
  test "an outcome the store records for a lost owner asks the home to pull it at once", ctx do
    registry = :"code_owner_pull_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    {:ok, _} = Registry.register(registry, :code_follow, nil)

    observe = %{
      executor_id: ctx.context.executor_id,
      home: ctx.context.home,
      owner: "owner",
      opts: [registry: registry],
      trace: Telemetry.metadata(ctx.claim),
      attached: nil
    }

    test = self()

    owner =
      spawn(fn ->
        begun = machine(ctx, {:turn, {:begin, Map.put(ctx.claim, :observe, observe)}})
        send(test, {:begun, begun})

        receive do
          :end -> :ok
        end
      end)

    assert_receive {:begun, {:ok, {:new, _r}}}
    Process.exit(owner, :kill)
    assert_receive :reconcile
    assert {:ok, 1} = Sync.flush(ctx.context, server: ctx.repo)

    assert [%{status: "stopped"}] = inbox(ctx)
  end

  # The owner stopped waiting for its settle (a store call that timed out)
  # and exited, but the settle committed: it announced nothing.
  test "an outcome its owner recorded but never announced is announced once the owner is gone",
       ctx do
    registry = :"code_owner_late_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    {:ok, _} = Registry.register(registry, :code_follow, nil)
    {:ok, _} = Registry.register(registry, {:index, ctx.context.home, "owner"}, :watch)

    observe = %{
      executor_id: ctx.context.executor_id,
      home: ctx.context.home,
      owner: "owner",
      opts: [registry: registry],
      trace: Telemetry.metadata(ctx.claim),
      attached: nil
    }

    test = self()

    owner =
      spawn(fn ->
        {:ok, {:new, r}} =
          machine(ctx, {:turn, {:begin, Map.put(ctx.claim, :observe, observe)}})

        {:ok, _change} = machine(ctx, {:turn, {:settle, r, "failed", :release}})
        send(test, :settled)

        receive do
          :end -> exit({:outcome_not_recorded, {:store_unavailable, :timeout}})
        end
      end)

    assert_receive :settled
    send(owner, :end)
    assert_receive {:coding_activity, _, "task", :failed}
    assert_receive :reconcile
  end

  # The store announces a lost owner's outcome from its own writer, so it
  # only signals: draining the journal there would call a store, the store
  # itself included, which waits on itself. The scope here names the test
  # as its store and its home, so any such call would reach the test.
  test "a lost owner's outcome is announced without the store calling a store its scope names",
       ctx do
    registry = :"code_owner_scope_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    {:ok, _} = Registry.register(registry, :code_follow, nil)
    {:ok, _} = Registry.register(registry, {:index, ctx.context.home, "owner"}, :watch)

    observe = %{
      executor_id: ctx.context.executor_id,
      home: ctx.context.home,
      owner: "owner",
      opts: [registry: registry],
      trace: Telemetry.metadata(ctx.claim),
      attached: nil,
      store: self(),
      repo: self()
    }

    test = self()

    owner =
      spawn(fn ->
        begun = machine(ctx, {:turn, {:begin, Map.put(ctx.claim, :observe, observe)}})
        send(test, {:begun, begun})

        receive do
          :end -> :ok
        end
      end)

    assert_receive {:begun, {:ok, {:new, _r}}}
    Process.exit(owner, :kill)
    assert_receive {:coding_activity, _, "task", :interrupted}
    assert_receive :reconcile
    refute_received {:"$gen_call", _from, _request}
  end

  test "a pre-dispatch failure never acquires a fence or repeats launch on restart", ctx do
    assert {:ok, {:new, r}} = machine(ctx, {:turn, {:begin, ctx.claim}})
    assert {:ok, 1} = machine(ctx, {:turn, :recover})
    assert {:ok, "interrupted"} = machine(ctx, {:turn, {:state, r}})
    assert {:ok, %{count: 0}} = machine(ctx, :restart_snapshot)
    assert {:ok, 1} = Sync.flush(ctx.context, server: ctx.repo)

    assert [%{status: "stopped"}] = inbox(ctx)
  end

  test "missing change, foreign generation and stale task revision cannot release or signal a result",
       ctx do
    assert {:ok, {:new, receipt}} = machine(ctx, {:turn, {:begin, ctx.claim}})
    stale = %{receipt | generation: "boot-old"}

    assert {:error, :stale_generation} =
             machine(ctx, {:turn, {:settle, stale, "completed", :release}})

    assert {:ok, change} = machine(ctx, {:turn, {:settle, receipt, "failed", :release}})
    later = %{change | seq: change.seq + 1}

    assert {:error, {:change_gap, 1}} =
             Repo.coding({:change, ctx.context.executor_id, later, nil}, server: ctx.repo)

    assert {:error, :unconfirmed_change} = machine(ctx, {:journal, {:ack, later}})
    assert [] = inbox(ctx)
    next = %{ctx.claim | request_id: "req2", turn_id: "next", expected_rev: 1, action: "continue"}
    assert {:error, {:stale_revision, 2}} = machine(ctx, {:turn, {:begin, next}})
    assert {:ok, {:new, second}} = machine(ctx, {:turn, {:begin, %{next | expected_rev: 2}}})
    assert second.thread_id == receipt.thread_id
  end
end
