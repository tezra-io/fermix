defmodule FermixCore.Coding.SessionTitleTest do
  @moduledoc """
  The title a session's row shows as the computer reads the session again:
  its CLI's own, its first prompt's when the CLI gave none, a stand-in when
  there is no prompt either, and the title Claude Code makes for a session
  Fermix runs, however late it lands.
  """
  use ExUnit.Case, async: true

  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.Workspace
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  setup do
    # A turn ends by the computer's clock. The store reads an hour later, so
    # what is written then is long after any turn here.
    now = System.os_time(:second) + 3600
    store = CodingStore.start!(clock: fn -> now end)
    {:ok, executor} = MachineStore.operation(:executor_id, server: store)
    folder = SafeRm.make_tmp_dir!("code-titles")
    on_exit(fn -> SafeRm.rm_rf!(folder) end)
    File.mkdir!(Path.join(folder, ".git"))
    # A turn's roots are physical: the session is listed where they are.
    {:ok, [dir]} = Workspace.physical_roots([folder])

    s = %{
      home: "home1",
      owner: "owner",
      account_id: "account",
      vendor: "claude",
      generation: "binding1",
      executor_id: executor
    }

    ctx = %{store: store, source: s, dir: dir, now: now}
    assert {:ok, :active} = catalog(ctx, {:activate, s})
    ctx
  end

  defp catalog(ctx, op), do: MachineStore.operation({:catalog, op}, server: ctx.store)

  defp entry(ctx, fields) do
    base = %{
      native_id: "native-1",
      native_turn: nil,
      title: nil,
      prompt_title: nil,
      generated: false,
      cwd: ctx.dir,
      root: ctx.dir,
      agent: "claude",
      source: "cli",
      model: "native_model",
      holder: "idle",
      quiet: false,
      updated_at: 5,
      project_id: "checkout",
      folder_id: "folder",
      archived: false
    }

    Map.merge(base, fields)
  end

  defp seen(ctx, row, s \\ nil), do: catalog(ctx, {:delta, s || ctx.source, [row]})

  defp shown(ctx) do
    assert {:ok, %{rows: [row]}} = catalog(ctx, {:list, ctx.source, %{}})
    Map.take(row, ~w(title revision updated_at activity)a)
  end

  defp listed(ctx, row) do
    assert {:ok, 1} = seen(ctx, row)
    assert {:ok, :approved} = catalog(ctx, {:grant, ctx.source, "folder", 1})

    assert {:ok, %{rows: [%{task_id: id}], change_cursor: cursor}} =
             catalog(ctx, {:list, ctx.source, %{}})

    {id, cursor}
  end

  # A Fermix turn `turn` begun on the listed session, its agent's own turn
  # not yet known. A session kept loaded runs it on the process it has.
  defp begun(ctx, id, turn) do
    assert {:ok, %{thread_id: thread, revision: rev}} = catalog(ctx, {:open, ctx.source, id})

    claim = %{
      holder: thread,
      source: :code,
      roots: [ctx.dir],
      cwd: ctx.dir,
      generation: "lease",
      actor: "phone",
      home: "home1",
      owner: "owner",
      request_id: "request-" <> turn,
      digest: "digest",
      action: "continue",
      expected_rev: rev,
      folder_revision: 2,
      vendor_config: %{},
      profile: ctx.source.generation,
      task_id: id,
      turn_id: turn,
      agent: "claude",
      folder_id: "folder",
      limit: 1
    }

    assert {:ok, {:new, r}} = machine(ctx, {:turn, {:begin, claim}})
    r
  end

  defp dispatched(ctx, r) do
    dispatch = {:dispatch, r.thread_id, "lease", "worker", 4242}
    assert {:ok, :dispatching} = machine(ctx, dispatch)
  end

  defp machine(ctx, op), do: MachineStore.operation(op, server: ctx.store)

  # A Fermix turn on the listed session, whose agent has begun its own turn
  # `native`. Returns what ends it.
  defp fermix_turn(ctx, id, native) do
    r = begun(ctx, id, "turn")
    dispatched(ctx, r)
    bound = {:bound, "native-1", nil, nil, nil}
    assert {:ok, :running} = machine(ctx, {:turn, {:transition, r, bound}})
    assert {:ok, :observed} = machine(ctx, {:turn, {:transition, r, {:observed, native, nil}}})
    fn -> assert {:ok, _} = machine(ctx, {:turn, {:settle, r, "completed", :idle}}) end
  end

  # A session Fermix ran and keeps loaded, titled by its first prompt.
  defp kept(ctx) do
    {id, cursor} = listed(ctx, entry(ctx, %{prompt_title: "Count the apples"}))
    fermix_turn(ctx, id, "prompt-1").()
    {id, cursor}
  end

  # A session Fermix ran and has unloaded since.
  defp unloaded(ctx) do
    {id, _cursor} = kept(ctx)
    assert {:ok, %{thread_id: thread}} = catalog(ctx, {:open, ctx.source, id})
    assert {:ok, _} = machine(ctx, {:reaped, thread, "lease", "worker", 4242})
  end

  # What a look reads once Claude Code wrote its own title at `at`.
  defp titled(ctx, at, fields) do
    title = %{native_turn: "prompt-1", title: "Apple totals", generated: true, updated_at: at}
    entry(ctx, Map.merge(title, fields))
  end

  test "a session its CLI named none is listed under its first prompt, else a stand-in", ctx do
    codex = %{ctx.source | vendor: "codex"}
    assert {:ok, :active} = catalog(ctx, {:activate, codex})
    prompt = "Fix the retries"

    rows = [
      {ctx.source, %{native_id: "a", title: "Retry fix", prompt_title: prompt}, "Retry fix"},
      {ctx.source, %{native_id: "b", prompt_title: prompt}, prompt},
      {ctx.source, %{native_id: "c"}, "Claude Code session"},
      {codex, %{native_id: "d", agent: "codex", prompt_title: prompt}, prompt},
      {codex, %{native_id: "e", agent: "codex"}, "Codex session"}
    ]

    for {s, fields, _title} <- rows, do: assert({:ok, 1} = seen(ctx, entry(ctx, fields), s))
    assert {:ok, %{rows: listed}} = catalog(ctx, {:list, ctx.source, %{}})
    assert Enum.sort(Enum.map(listed, & &1.title)) == Enum.sort(Enum.map(rows, &elem(&1, 2)))
  end

  test "a session listed under a stand-in takes its prompt's title at the next look, its file unchanged",
       ctx do
    row = entry(ctx, %{})
    {_id, cursor} = listed(ctx, Map.drop(row, [:prompt_title, :generated]))
    before = shown(ctx)
    assert before.title == "Claude Code session"

    prompted = %{row | prompt_title: "Fix the retries"}
    assert {:ok, 1} = seen(ctx, prompted)
    assert shown(ctx) == %{before | title: "Fix the retries"}

    assert {:ok, %{rows: [%{title: "Fix the retries"}]}} =
             catalog(ctx, {:changes, ctx.source, cursor, 50})

    assert {:ok, 0} = seen(ctx, prompted)

    # The CLI's own title takes its place, and no prompt takes the CLI's.
    assert {:ok, 1} = seen(ctx, %{row | title: "Retry fix", updated_at: 6})
    assert {:ok, _} = seen(ctx, %{prompted | updated_at: 7})
    assert %{title: "Retry fix"} = shown(ctx)
  end

  test "a prompt never replaces the owner's name, a stand-in's own words included", ctx do
    {id, _cursor} = listed(ctx, entry(ctx, %{}))
    name = "Claude Code session"
    update = %{"task_id" => id, "expected_rev" => shown(ctx).revision, "title" => name}
    assert {:ok, _} = catalog(ctx, {:update, ctx.source, update})
    assert {:ok, 0} = seen(ctx, entry(ctx, %{prompt_title: "Fix the retries"}))
    assert %{title: ^name} = shown(ctx)
  end

  test "a look that only learns where a title came from is no change to a session", ctx do
    row = entry(ctx, %{title: "Retry fix"})
    listed(ctx, Map.drop(row, [:prompt_title, :generated]))
    assert {:ok, 0} = seen(ctx, %{row | generated: true})
  end

  # Claude Code writes the title once its turn has ended. The watcher's look
  # names no holder; a full scan's names Fermix's own kept process.
  for {look, holder} <- [{"the watcher", nil}, {"a full scan", "external"}] do
    test "a title Claude Code makes after Fermix's turn reaches the row through #{look}, as no other app's write",
         ctx do
      {_id, cursor} = kept(ctx)
      before = shown(ctx)
      assert %{title: "Count the apples", activity: "idle"} = before

      row = titled(ctx, ctx.now, %{holder: unquote(holder), quiet: unquote(holder) && true})
      assert {:ok, 1} = seen(ctx, row)
      assert shown(ctx) == %{before | title: "Apple totals"}
      # No minute of another app's writes is open, which would end by moving its time.
      assert {:ok, nil} = catalog(ctx, {:writes, ctx.now})

      assert {:ok, %{rows: [%{title: "Apple totals"}]}} =
               catalog(ctx, {:changes, ctx.source, cursor, 50})

      # The other look, and any later one, finds nothing new to say.
      other =
        if unquote(holder),
          do: %{holder: nil, quiet: nil},
          else: %{holder: "external", quiet: true}

      assert {:ok, 0} = seen(ctx, Map.merge(row, other))
      assert shown(ctx) == %{before | title: "Apple totals"}
    end
  end

  # The next Send's own native turn is known only once its CLI answers.
  for {look, holder} <- [{"the watcher", nil}, {"a full scan", "external"}],
      dispatched <- [false, true] do
    test "a title through #{look} is Claude Code's own while the next Send waits for its CLI, dispatched: #{dispatched}",
         ctx do
      {id, _cursor} = kept(ctx)
      r = begun(ctx, id, "next")
      if unquote(dispatched), do: dispatched(ctx, r)
      before = shown(ctx)
      assert %{title: "Count the apples", activity: "running"} = before

      row = titled(ctx, ctx.now, %{holder: unquote(holder), quiet: unquote(holder) && true})
      assert {:ok, 1} = seen(ctx, row)
      assert shown(ctx) == %{before | title: "Apple totals"}
      assert {:ok, nil} = catalog(ctx, {:writes, ctx.now})
    end
  end

  test "a prompt from another app is its own write while the next Send waits for its CLI", ctx do
    {id, _cursor} = kept(ctx)
    begun(ctx, id, "next")
    before = shown(ctx)
    row = titled(ctx, ctx.now, %{native_turn: "prompt-9", holder: nil})
    assert {:ok, 1} = seen(ctx, row)
    assert %{title: "Apple totals", updated_at: at, revision: rev} = shown(ctx)
    assert {at, rev} == {ctx.now, before.revision + 1}
    assert {:ok, lapses} = catalog(ctx, {:writes, ctx.now})
    assert is_integer(lapses)
  end

  # Another app opened the session after Fermix's process left it.
  test "a title is another app's write in a session that app holds, however a look tells", ctx do
    unloaded(ctx)
    held = entry(ctx, %{native_turn: "prompt-1", holder: "external", quiet: true, updated_at: 6})
    row = titled(ctx, ctx.now, %{holder: nil, quiet: nil})
    assert {:ok, 1} = seen(ctx, held)
    assert {:ok, 1} = seen(ctx, row)
    assert %{title: "Apple totals", activity: "open_elsewhere", updated_at: at} = shown(ctx)
    assert at == ctx.now
  end

  test "a title read with another app's hold on an unloaded session is that app's write", ctx do
    unloaded(ctx)
    row = titled(ctx, ctx.now, %{holder: "external", quiet: true})
    assert {:ok, 1} = seen(ctx, row)
    assert %{title: "Apple totals", activity: "open_elsewhere", updated_at: at} = shown(ctx)
    assert at == ctx.now
  end

  test "a title that says what the prompt's did is still Claude Code's own late write", ctx do
    kept(ctx)
    before = shown(ctx)
    assert {:ok, _} = seen(ctx, titled(ctx, ctx.now, %{title: "Count the apples", holder: nil}))
    assert shown(ctx) == before
  end

  test "a title Claude Code makes while Fermix's turn runs shows at once", ctx do
    {id, _cursor} = listed(ctx, entry(ctx, %{prompt_title: "Count the apples"}))
    ended = fermix_turn(ctx, id, "prompt-1")
    before = shown(ctx)
    assert %{activity: "running"} = before
    assert {:ok, 1} = seen(ctx, titled(ctx, ctx.now, %{holder: nil}))
    assert shown(ctx) == %{before | title: "Apple totals"}
    ended.()
    assert %{title: "Apple totals", activity: "idle"} = shown(ctx)
  end

  test "another app's write to a session Fermix ran still reads open elsewhere, its title known",
       ctx do
    kept(ctx)
    earlier = titled(ctx, ctx.now - 30, %{holder: nil})
    assert {:ok, 1} = seen(ctx, earlier)
    assert %{activity: "idle"} = shown(ctx)
    assert {:ok, _} = seen(ctx, %{earlier | updated_at: ctx.now})
    assert %{title: "Apple totals", activity: "open_elsewhere"} = shown(ctx)
  end

  test "a name given in the CLI shows on a session Fermix ran, and is another app's write", ctx do
    kept(ctx)
    named = titled(ctx, ctx.now, %{title: "Orchard", generated: false, holder: nil})
    assert {:ok, 1} = seen(ctx, named)
    assert %{title: "Orchard", activity: "open_elsewhere"} = shown(ctx)
  end

  test "a title that lands after the owner named the session changes nothing", ctx do
    {id, _cursor} = kept(ctx)
    update = %{"task_id" => id, "expected_rev" => shown(ctx).revision, "title" => "Orchard"}
    assert {:ok, _} = catalog(ctx, {:update, ctx.source, update})
    assert {:ok, _} = seen(ctx, titled(ctx, ctx.now, %{holder: nil}))
    assert %{title: "Orchard"} = shown(ctx)
  end
end
