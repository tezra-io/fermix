defmodule FermixCore.Coding.SessionTitleTest do
  @moduledoc """
  The title a session's row shows as the computer reads the session again:
  its CLI's own, its first prompt's when the CLI gave none, a stand-in when
  there is no prompt either, and the title Claude Code makes for a session
  Fermix runs, however late it lands. What Claude Code writes as Fermix
  closes it changes nothing the row shows.
  """
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.Workspace
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  setup context do
    # A turn ends by the computer's clock. The store reads an hour later, so
    # what is written then is long after any turn here. A test of the minute
    # a close falls in reads at the clock the close is recorded by.
    now = System.os_time(:second) + Map.get(context, :ahead_s, 3600)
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
    closed(ctx, id)
  end

  defp closed(ctx, id) do
    assert {:ok, :released} = machine(ctx, {:reaped, thread(ctx, id), "lease", "worker", 4242})
  end

  defp closing(ctx, id),
    do: assert({:ok, :closing} = machine(ctx, {:closing, thread(ctx, id), "lease"}))

  defp thread(ctx, id) do
    assert {:ok, %{thread_id: thread}} = catalog(ctx, {:open, ctx.source, id})
    thread
  end

  # A kept session whose turn ended ten minutes ago.
  defp rested(ctx) do
    {id, _cursor} = kept(ctx)

    write(ctx, """
    UPDATE coding_turns SET ended_at=ended_at-600;
    UPDATE coding_tasks SET updated_at=updated_at-600;
    UPDATE coding_threads SET observed_at=observed_at-600;
    """)

    id
  end

  defp write(ctx, sql) do
    {:ok, conn} = Sqlite3.open(:sys.get_state(ctx.store).path, mode: :readwrite)
    :ok = Sqlite3.execute(conn, sql)
    :ok = Sqlite3.close(conn)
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
    # Its title, and then whose write it was.
    assert {:ok, 2} = seen(ctx, named)
    assert %{title: "Orchard", activity: "open_elsewhere"} = shown(ctx)
  end

  # Fermix closes a session it kept ten minutes, and Claude Code writes its
  # last records there as it goes. The watcher's look names no holder and can
  # come before the store learns the process is gone or after; a full scan's
  # names that process where it read the live list while it was there. After
  # a long turn the end of the file no longer holds its prompt, and a look
  # names none. A terminal may have used the session in those ten minutes:
  # its prompt is then the last one, and no more was asked since. Most of
  # those records carry no date, so the file is newer than its last dated one.
  # Only a full scan says when it read the list.
  for {look, holder, order} <- [
        {"the watcher", nil, :seen_first},
        {"the watcher", nil, :closed_first},
        {"a full scan", "external", :seen_first},
        {"a full scan", "external", :closed_first}
      ],
      last <- ["prompt-1", "prompt-9"],
      named <- [true, false],
      dated <- [true, false] do
    test "what Claude Code writes as Fermix closes it is no other app's write through #{look}, #{order}, after #{last}, named: #{named}, dated: #{dated}",
         ctx do
      id = rested(ctx)
      last = unquote(last)
      earlier = entry(ctx, %{native_turn: last, updated_at: 7, holder: nil})
      if last == "prompt-9", do: assert({:ok, 1} = seen(ctx, earlier))
      before = shown(ctx)
      closing(ctx, id)
      at = System.os_time(:second)
      fields = %{native_turn: if(unquote(named), do: last), updated_at: at, written_at: at}
      fields = if unquote(dated), do: fields, else: %{fields | updated_at: 7}
      listed = if unquote(holder), do: at
      row = entry(ctx, Map.merge(fields, %{holder: unquote(holder), listed_at: listed}))
      steps = [fn -> assert({:ok, 0} = seen(ctx, row)) end, fn -> closed(ctx, id) end]
      steps = if unquote(order) == :seen_first, do: steps, else: Enum.reverse(steps)
      Enum.each(steps, & &1.())

      assert {:ok, nil} = catalog(ctx, {:writes, at})
      assert {:ok, []} = catalog(ctx, {:lapse, at, at + 60})
      assert shown(ctx) == before
    end
  end

  # The file's time says whose write a look saw, and its newest dated record
  # how late the session was worked in: opened or closed in a terminal, with
  # nothing asked, it has a new file time and an old last record.
  test "a terminal that only opened a session Fermix ran leaves its row as it is", ctx do
    unloaded(ctx)
    before = shown(ctx)
    assert %{activity: "idle"} = before
    opened = %{native_turn: "prompt-1", holder: nil, updated_at: 7, written_at: ctx.now}
    assert {:ok, 0} = seen(ctx, entry(ctx, opened))
    assert shown(ctx) == before
    assert {:ok, nil} = catalog(ctx, {:writes, ctx.now})

    assert {:ok, _} = seen(ctx, entry(ctx, %{opened | updated_at: ctx.now}))
    assert %{activity: "open_elsewhere"} = shown(ctx)
  end

  test "a terminal that only opened a free session leaves its time and starts no minute", ctx do
    {id, _cursor} = listed(ctx, entry(ctx, %{title: "Count the apples"}))
    before = shown(ctx)
    assert %{updated_at: 5, activity: "idle"} = before
    opened = %{title: "Count the apples", holder: nil, updated_at: 5, written_at: ctx.now}
    assert {:ok, 1} = seen(ctx, entry(ctx, opened))
    # The terminal may still have it, which the next list of live ones tells.
    assert {:ok, %{holder: "unknown"}} = catalog(ctx, {:open, ctx.source, id})
    assert shown(ctx) == %{before | revision: before.revision + 1}
    assert {:ok, nil} = catalog(ctx, {:writes, ctx.now})
  end

  test "a title Claude Code writes long after its last dated record is Fermix's until the file's time",
       ctx do
    kept(ctx)
    before = shown(ctx)
    late = titled(ctx, 7, %{holder: nil, written_at: ctx.now})
    assert {:ok, 1} = seen(ctx, late)
    assert {:ok, 0} = seen(ctx, %{late | updated_at: ctx.now + 5, written_at: ctx.now + 5})
    assert shown(ctx) == %{before | title: "Apple totals"}
    assert {:ok, nil} = catalog(ctx, {:writes, ctx.now + 5})
  end

  # Records the CLI adds as it takes the name end a few seconds after it; a
  # file written later than that has been in another app since.
  for {written, holder, moved} <- [{5, "idle", false}, {6, "unknown", true}] do
    test "a file written #{written} s after Fermix named a free session leaves it #{holder}",
         ctx do
      {id, _cursor} = listed(ctx, entry(ctx, %{title: "Count the apples"}))
      name = %{"task_id" => id, "expected_rev" => shown(ctx).revision, "title" => "Orchard"}
      assert {:ok, _} = catalog(ctx, {:renamed, ctx.source, name})
      %{updated_at: at} = shown(ctx)

      row = %{title: "Orchard", holder: nil, updated_at: ctx.now + 2}
      row = entry(ctx, Map.put(row, :written_at, ctx.now + unquote(written)))
      assert {:ok, _} = seen(ctx, row)
      assert {:ok, %{holder: unquote(holder)}} = catalog(ctx, {:open, ctx.source, id})
      assert shown(ctx).updated_at == if(unquote(moved), do: ctx.now + 2, else: at)
    end
  end

  test "a prompt another app sends as Fermix closes the session is that app's write", ctx do
    id = rested(ctx)
    before = shown(ctx)
    closing(ctx, id)
    at = System.os_time(:second)
    row = entry(ctx, %{native_turn: "prompt-9", updated_at: at, holder: nil})
    assert {:ok, 1} = seen(ctx, row)
    closed(ctx, id)
    assert %{updated_at: ^at, revision: rev} = shown(ctx)
    assert rev == before.revision + 1
    assert {:ok, due} = catalog(ctx, {:writes, at})
    assert due == at + 60
  end

  # The list says another app works in the session until that app's minute
  # ends. A close in that minute, recorded first or only seen done, neither
  # ends it early, which no row change would tell, nor starts another.
  for recorded <- [true, false] do
    @tag ahead_s: 0
    test "a close leaves another app's minute to end as any does, recorded: #{recorded}", ctx do
      id = rested(ctx)
      wrote = ctx.now - 20

      assert {:ok, 1} =
               seen(ctx, entry(ctx, %{native_turn: "prompt-9", updated_at: wrote, holder: nil}))

      before = shown(ctx)
      assert %{activity: "open_elsewhere", updated_at: ^wrote} = before

      if unquote(recorded) do
        closing(ctx, id)
        at = System.os_time(:second)
        assert {:ok, 0} = seen(ctx, entry(ctx, %{native_turn: nil, updated_at: at, holder: nil}))
      end

      closed(ctx, id)
      assert shown(ctx) == before
      assert {:ok, due} = catalog(ctx, {:writes, ctx.now})
      assert due == wrote + 60
      assert {:ok, [%{changed: 1}]} = catalog(ctx, {:lapse, ctx.now, due})
      assert %{updated_at: ^wrote, revision: rev} = shown(ctx)
      assert rev == before.revision + 1
    end
  end

  @tag ahead_s: 0
  test "a process seen gone as another app's minute runs out leaves that minute its end", ctx do
    id = rested(ctx)
    wrote = ctx.now - 60
    row = entry(ctx, %{native_turn: "prompt-9", updated_at: wrote, holder: nil})
    assert {:ok, 1} = seen(ctx, row)
    before = shown(ctx)
    closed(ctx, id)
    assert {:ok, [%{changed: 1}]} = catalog(ctx, {:lapse, ctx.now - 1, ctx.now})
    assert shown(ctx).revision == before.revision + 1
  end

  # The exact seconds: a turn that ended at 1000, a close recorded at 2000
  # and seen done at 2010.
  for {at, moved} <- [{1005, 0}, {1006, 1}, {1999, 1}, {2000, 0}, {2015, 0}, {2016, 1}] do
    test "a write at #{at} that names no prompt moves the row #{moved} times", ctx do
      kept(ctx)
      write(ctx, "UPDATE coding_turns SET ended_at=1000; UPDATE coding_tasks SET updated_at=900;")
      write(ctx, "UPDATE coding_threads SET closing_at=2000,closed_at=2010;")
      row = entry(ctx, %{native_turn: nil, updated_at: unquote(at), holder: nil})
      assert {:ok, unquote(moved)} = seen(ctx, row)
    end
  end

  # A close whose process was never seen gone, or only at the next start,
  # still ends: Fermix waits half a minute for a process to go.
  for closed <- ["NULL", "90000"], {at, moved} <- [{2035, 0}, {2036, 1}] do
    test "a close recorded at 2000 and seen done at #{closed} moves the row #{moved} times by a write at #{at}",
         ctx do
      kept(ctx)
      write(ctx, "UPDATE coding_turns SET ended_at=1000; UPDATE coding_tasks SET updated_at=900;")
      write(ctx, "UPDATE coding_threads SET closing_at=2000,closed_at=#{unquote(closed)};")
      row = entry(ctx, %{native_turn: nil, updated_at: unquote(at), holder: nil})
      assert {:ok, unquote(moved)} = seen(ctx, row)
    end
  end

  test "what the CLI wrote as it ended by itself opens no minute, seen before its process is",
       ctx do
    id = rested(ctx)
    before = shown(ctx)
    at = System.os_time(:second)
    row = entry(ctx, %{native_turn: "prompt-1", updated_at: at, holder: nil})
    assert {:ok, 0} = seen(ctx, row)
    closed(ctx, id)
    assert {:ok, nil} = catalog(ctx, {:writes, at})
    assert {:ok, []} = catalog(ctx, {:lapse, at, at + 60})
    assert shown(ctx) == before
  end

  # Fermix's own prompt is the last, so only the time says who wrote. A
  # process that ended by itself is only seen gone, at `closed`.
  for {closed, after_s, minute} <- [
        {false, 5, false},
        {false, 6, true},
        {true, 5, false},
        {true, 6, true}
      ] do
    test "a write #{after_s} s after Fermix's last opens a minute: #{minute}, its process seen gone: #{closed}",
         ctx do
      kept(ctx)
      at = ctx.now - 30

      last =
        if unquote(closed), do: "coding_threads SET closed_at", else: "coding_turns SET ended_at"

      write(ctx, "UPDATE #{last}=#{at - unquote(after_s)};")
      row = entry(ctx, %{native_turn: "prompt-1", updated_at: at, holder: nil})
      assert {:ok, moved} = seen(ctx, row)
      assert {:ok, due} = catalog(ctx, {:writes, ctx.now})
      assert {moved, is_integer(due)} == if(unquote(minute), do: {1, true}, else: {0, false})
    end
  end

  test "a live list read before Fermix closed a session names Fermix's own process, a later one another app's",
       ctx do
    id = rested(ctx)
    read_at = System.os_time(:second)
    closed(ctx, id)
    live = %{"native-1" => :working}
    assert {:ok, []} = catalog(ctx, {:holders, ctx.source, live, read_at})
    assert %{activity: "idle"} = shown(ctx)
    assert {:ok, [^id]} = catalog(ctx, {:holders, ctx.source, live, ctx.now})
    assert %{activity: "open_elsewhere"} = shown(ctx)
  end

  test "a full scan that read the live list after Fermix closed a session names another app's hold",
       ctx do
    id = rested(ctx)
    closing(ctx, id)
    at = System.os_time(:second)
    closed(ctx, id)
    row = entry(ctx, %{native_turn: nil, updated_at: at, holder: "external", listed_at: ctx.now})
    assert {:ok, 1} = seen(ctx, row)
    assert %{activity: "open_elsewhere"} = shown(ctx)
  end

  # The file grew more than a look reads of its end while Fermix kept the
  # session: a prompt may be in what the look did not read, and is not
  # Fermix's.
  test "a write that names no prompt before Fermix closes the session is another app's", ctx do
    id = rested(ctx)
    at = System.os_time(:second)
    before = shown(ctx)
    look = &entry(ctx, %{native_turn: &1, updated_at: at, holder: nil})
    assert {:ok, 0} = seen(ctx, look.("prompt-1"))
    assert shown(ctx) == before
    assert {:ok, 1} = seen(ctx, look.(nil))
    assert shown(ctx).revision == before.revision + 1
    assert {:error, :stale_generation} = machine(ctx, {:closing, thread(ctx, id), "other"})
  end

  # What a long turn wrote last can be looked at once the turn has ended.
  test "the end of a long turn, which names no prompt, is Fermix's own", ctx do
    kept(ctx)
    before = shown(ctx)
    ended = before.updated_at
    assert {:ok, 0} = seen(ctx, entry(ctx, %{native_turn: nil, updated_at: ended, holder: nil}))
    assert shown(ctx) == before
  end

  # A computer that stopped learns only at its next start that the process is
  # gone, after another app may have used the session, in a turn long enough
  # that the end of the file names no prompt.
  for prompt <- ["prompt-9", nil] do
    test "a write by another app before the store learned of the close moves the session's time, prompt #{inspect(prompt)}",
         ctx do
      id = rested(ctx)
      at = System.os_time(:second)
      before = shown(ctx)
      closed(ctx, id)
      row = entry(ctx, %{native_turn: unquote(prompt), updated_at: at, holder: nil})
      assert {:ok, 1} = seen(ctx, row)
      assert %{updated_at: ^at, revision: rev} = shown(ctx)
      assert rev == before.revision + 1
    end
  end

  test "a write that names no prompt is another app's after that app's prompt or well after the close",
       ctx do
    id = rested(ctx)
    at = System.os_time(:second)
    unnamed = &entry(ctx, %{native_turn: nil, updated_at: &1, holder: nil})

    assert {:ok, 1} =
             seen(ctx, entry(ctx, %{native_turn: "prompt-9", updated_at: 7, holder: nil}))

    assert {:ok, 1} = seen(ctx, unnamed.(at))
    assert %{updated_at: ^at} = shown(ctx)
    closed(ctx, id)
    assert {:ok, 1} = seen(ctx, unnamed.(ctx.now))
    assert %{updated_at: last, activity: "open_elsewhere"} = shown(ctx)
    assert last == ctx.now
  end

  test "a write that names no prompt well after Fermix closed the session is another app's",
       ctx do
    unloaded(ctx)
    assert {:ok, 1} = seen(ctx, entry(ctx, %{native_turn: nil, updated_at: ctx.now, holder: nil}))
    assert %{updated_at: last, activity: "open_elsewhere"} = shown(ctx)
    assert last == ctx.now
  end

  test "a title that lands after the owner named the session changes nothing", ctx do
    {id, _cursor} = kept(ctx)
    update = %{"task_id" => id, "expected_rev" => shown(ctx).revision, "title" => "Orchard"}
    assert {:ok, _} = catalog(ctx, {:update, ctx.source, update})
    assert {:ok, _} = seen(ctx, titled(ctx, ctx.now, %{holder: nil}))
    assert %{title: "Orchard"} = shown(ctx)
  end
end
