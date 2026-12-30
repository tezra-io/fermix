defmodule FermixCore.Coding.RowChangesTest do
  @moduledoc """
  An app that kept its rows asks for what changed since: an answer with no row
  says that each of them is still what a page of the list would show. Each fact
  a row shows is moved here, and the rows held are compared with a new page.
  """
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.OneShot
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.Workspace
  alias FermixCore.StoreSql
  alias FermixTestSupport.SafeRm

  # Earlier than any time SQLite's own clock gives a turn or a close here.
  @now 1_765_432_100
  @personal ".claude/settings.local.json"

  setup do
    home = SafeRm.make_tmp_dir!("code-row-changes")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    folder = Path.join(home, "orchard")
    File.mkdir_p!(Path.join(folder, ".git"))
    {:ok, [dir]} = Workspace.physical_roots([folder])
    clock = start_supervised!({Agent, fn -> @now end})
    ctx = started(%{path: MachineStore.path(home), clock: clock, dir: dir})

    s = %{
      home: "home1",
      owner: "owner",
      account_id: "account",
      vendor: "claude",
      generation: "binding1",
      executor_id: machine(ctx, :executor_id)
    }

    ctx = Map.put(ctx, :source, s)
    catalog(ctx, {:activate, s})
    assert 1 = seen(ctx, %{})
    :approved = catalog(ctx, {:grant, s, "folder", 1})
    ctx
  end

  defp started(ctx) do
    clock = fn -> Agent.get(ctx.clock, & &1) end
    child = {MachineStore, name: nil, path: ctx.path, open?: true, clock: clock}
    Map.put(ctx, :store, start_supervised!(Supervisor.child_spec(child, id: :store)))
  end

  defp machine(ctx, op) do
    assert {:ok, result} = MachineStore.operation(op, server: ctx.store)
    result
  end

  defp catalog(ctx, op), do: machine(ctx, {:catalog, op})
  defp operation(ctx, op), do: MachineStore.operation({:catalog, op}, server: ctx.store)
  defp later(ctx, seconds), do: Agent.update(ctx.clock, &(&1 + seconds))

  # A look at the session's file, idle for ten minutes but for `fields`.
  defp seen(ctx, fields) do
    row = %{
      native_id: "native-1",
      native_turn: nil,
      title: "Count the apples",
      cwd: ctx.dir,
      root: ctx.dir,
      agent: "claude",
      source: "cli",
      model: "native_model",
      holder: "idle",
      quiet: false,
      updated_at: @now - 600,
      project_id: "checkout",
      folder_id: "folder",
      archived: false
    }

    catalog(ctx, {:delta, ctx.source, [Map.merge(row, fields)]})
  end

  defp page(ctx) do
    page = catalog(ctx, {:list, ctx.source, %{}})
    {shown(page.rows), page.change_cursor}
  end

  # A row's `observed_at` alone can trail (PROTOCOL.md, *List changes*).
  defp shown(rows), do: Map.new(rows, &{&1.task_id, Map.delete(&1, :observed_at)})

  defp task(ctx) do
    assert {rows, _cursor} = page(ctx)
    assert [id] = Map.keys(rows)
    catalog(ctx, {:open, ctx.source, id})
  end

  # What the app holds once it asked for the changes: `how` is whether they
  # named the row or the list is to be read again.
  defp caught_up(ctx, {held, cursor}) do
    case operation(ctx, {:changes, ctx.source, cursor, 50}) do
      {:ok, %{more: false} = page} ->
        gone = for %{task_id: id} <- page.removed, do: id
        {:named, held |> Map.drop(gone) |> Map.merge(shown(page.rows)), page.change_cursor}

      {:error, :stale_page} ->
        {rows, cursor} = page(ctx)
        {:read_again, rows, cursor}
    end
  end

  # `change` moves what the page shows, and the app that asks learns of it.
  defp learns(ctx, how, change) do
    {held, cursor} = before = page(ctx)
    change.()
    {now, _} = page(ctx)
    assert now != held, "the page shows nothing new"
    assert {^how, ^now, next} = caught_up(ctx, before)
    assert next != cursor
    assert {:named, ^now, ^next} = caught_up(ctx, {now, next})
  end

  defp only(ctx) do
    {rows, _} = page(ctx)
    [row] = Map.values(rows)
    row
  end

  # A turn Fermix runs on the session, whose CLI said which session it is.
  defp running(ctx, settings \\ %{}) do
    task = task(ctx)

    claim = %{
      holder: task.thread_id,
      source: :code,
      roots: [ctx.dir],
      cwd: ctx.dir,
      generation: "lease",
      actor: "phone",
      home: "home1",
      owner: "owner",
      request_id: "request",
      digest: "digest",
      action: "continue",
      expected_rev: task.revision,
      folder_revision: 2,
      vendor_config: settings,
      profile: ctx.source.generation,
      task_id: task.task_id,
      turn_id: "turn",
      agent: "claude",
      folder_id: "folder",
      limit: 1
    }

    {:new, r} = machine(ctx, {:turn, {:begin, claim}})
    :dispatching = machine(ctx, {:dispatch, r.thread_id, "lease", "worker", 4242})
    :running = transition(ctx, r, {:bound, "native-1", nil, nil, nil})
    :observed = transition(ctx, r, {:observed, "prompt-1", nil})
    r
  end

  defp transition(ctx, r, step), do: machine(ctx, {:turn, {:transition, r, step}})

  # A session whose turn Fermix ran ended at `ended_at`, its process kept.
  defp kept(ctx, ended_at) do
    r = running(ctx)
    machine(ctx, {:turn, {:settle, r, "completed", :idle}})
    stored(ctx, "UPDATE coding_turns SET ended_at=#{ended_at};")
    stored(ctx, "UPDATE coding_threads SET observed_at=#{ended_at};")
    r
  end

  defp stored(ctx, sql) do
    {:ok, conn} = Sqlite3.open(ctx.path, mode: :readwrite)
    :ok = Sqlite3.execute(conn, sql)
    :ok = Sqlite3.close(conn)
  end

  # The secret this store seals its cursors with.
  defp secret(ctx) do
    {:ok, conn} = Sqlite3.open(ctx.path, mode: :readonly)
    {:ok, [[secret]]} = StoreSql.query_all(conn, "SELECT secret FROM coding_index", [])
    :ok = Sqlite3.close(conn)
    secret
  end

  # A chat run of an agent in the session's folder, which changed its settings.
  defp chat_run(ctx) do
    run = %{
      id: "hr_0a1b2c3d4e5f",
      vendor: "claude",
      status: "starting",
      worktree_root: ctx.dir,
      lock_roots: [ctx.dir]
    }

    claim = OneShot.claim(run, "home1", 2)
    one_shot = &machine(ctx, {:one_shot, ctx.source.executor_id, &1})
    :reserved = one_shot.({:start, run, claim})
    changes = %{Path.join(ctx.dir, "tools") => %{".claude/settings.json" => "before"}}
    File.mkdir_p!(Path.join(ctx.dir, "tools"))
    fn -> one_shot.({:finish, run.id, "completed", nil, changes}) end
  end

  test "an app with nothing new to learn keeps its place", ctx do
    {held, cursor} = page(ctx)
    later(ctx, 3_600)
    assert {:named, ^held, ^cursor} = caught_up(ctx, {held, cursor})
  end

  test "a stop the owner asked for", ctx do
    r = running(ctx)
    learns(ctx, :named, fn -> transition(ctx, r, {:stopping, task(ctx).revision}) end)
    assert %{activity: "stopping", restriction: "stopping"} = only(ctx)
  end

  test "settings a chat's run changed, and their review", ctx do
    learns(ctx, :named, chat_run(ctx))
    assert %{restriction: "vendor_config_changed"} = only(ctx)
    accept = {:config_review, {:resolve_run, "hr_0a1b2c3d4e5f", :accepted}}
    learns(ctx, :named, fn -> assert machine(ctx, accept) == 1 end)
    assert %{restriction: nil} = only(ctx)
  end

  test "settings a turn changed, for the other sessions in its folder", ctx do
    settings = &%{ctx.dir => %{".claude/settings.json" => &1}}
    r = running(ctx, settings.("before"))
    assert 1 = seen(ctx, %{native_id: "native-2"})
    r = Map.put(r, :after_config, settings.("after"))
    learns(ctx, :named, fn -> machine(ctx, {:turn, {:settle, r, "completed", :idle}}) end)
    {rows, _} = page(ctx)
    assert ["vendor_config_changed", "vendor_config_changed"] = restrictions(rows)
  end

  test "settings a turn changed in its main checkout, for the other sessions in its worktree",
       ctx do
    main = Path.join(Path.dirname(ctx.dir), "main")
    settings = &%{main => %{"only" => @personal, @personal => &1}}
    r = running(ctx, settings.("before"))
    assert 1 = seen(ctx, %{native_id: "native-2"})
    r = Map.put(r, :after_config, settings.("after"))
    learns(ctx, :named, fn -> machine(ctx, {:turn, {:settle, r, "completed", :idle}}) end)
    {rows, _} = page(ctx)
    assert ["vendor_config_changed", "vendor_config_changed"] = restrictions(rows)
  end

  defp restrictions(rows), do: for({_id, row} <- rows, do: row.restriction)

  test "the end of a minute of another app's writes", ctx do
    assert 1 = seen(ctx, %{updated_at: @now - 10})
    assert %{activity: "open_elsewhere"} = only(ctx)
    learns(ctx, :named, fn -> later(ctx, 50) end)
    assert %{activity: "idle"} = only(ctx)
  end

  # The list's order, by title.
  defp order(ctx), do: for(row <- catalog(ctx, {:list, ctx.source, %{}}).rows, do: row.title)

  defp now(ctx), do: Agent.get(ctx.clock, & &1)
  defp wrote(ctx, fields \\ %{}), do: seen(ctx, Map.put(fields, :updated_at, now(ctx)))
  defp lapsed(ctx), do: catalog(ctx, {:lapse, now(ctx) - 1, now(ctx)})

  test "two sessions at work in other apps keep their places until each one's work ends", ctx do
    second = %{native_id: "native-2", title: "Prune the pears"}
    assert 1 = wrote(ctx)
    later(ctx, 1)
    assert 1 = wrote(ctx, second)
    began = now(ctx)
    before = page(ctx)

    # Ten minutes of both writing, in turns, none silent for a minute.
    for _ <- 1..20 do
      later(ctx, 15)
      assert 0 = wrote(ctx)
      later(ctx, 15)
      assert 0 = wrote(ctx, second)
      assert order(ctx) == ["Prune the pears", "Count the apples"]
    end

    assert {:named, held, _cursor} = caught_up(ctx, before)
    assert held == elem(before, 0)

    # The second one's work ends, then the first one's: each takes its last write.
    later(ctx, 40)
    assert 0 = wrote(ctx)
    later(ctx, 20)
    assert [%{changed: 1}] = lapsed(ctx)
    {rows, _cursor} = page(ctx)
    assert %{activity: "idle", updated_at: at} = titled(rows, "Prune the pears")
    assert at == began + 600
    assert %{activity: "open_elsewhere"} = titled(rows, "Count the apples")

    later(ctx, 40)
    assert [%{changed: 1}] = lapsed(ctx)
    assert order(ctx) == ["Count the apples", "Prune the pears"]

    # New work starts at the top again.
    assert 1 = wrote(ctx, second)
    assert order(ctx) == ["Prune the pears", "Count the apples"]
  end

  # A minute ends by itself while the owner writes a message: only what the row
  # shows moves, so what is sent with the revision read before it still holds.
  test "the end of another app's minute moves the row and never its revision", ctx do
    assert 1 = wrote(ctx)
    wrote = only(ctx)
    before = page(ctx)
    later(ctx, 60)
    assert [%{changed: 1}] = lapsed(ctx)
    assert %{activity: "idle", revision: revision} = only(ctx)
    assert revision == wrote.revision
    assert {:named, held, _cursor} = caught_up(ctx, before)
    assert held == elem(page(ctx), 0)
    named = %{"task_id" => wrote.task_id, "expected_rev" => wrote.revision, "pinned" => true}
    assert %{revision: moved} = catalog(ctx, {:update, ctx.source, named})
    assert moved == wrote.revision + 1
  end

  defp titled(rows, title), do: rows |> Map.values() |> Enum.find(&(&1.title == title))

  test "a Claude session keeps its place through a long silence its live list calls work", ctx do
    read = fn live -> catalog(ctx, {:holders, ctx.source, live, now(ctx)}) end
    assert [_] = read.(%{"native-1" => :working})
    assert %{updated_at: began, activity: "open_elsewhere"} = only(ctx)
    assert began == now(ctx)

    later(ctx, 5)
    working = %{holder: "external"}
    assert 1 = wrote(ctx, working)
    assert %{updated_at: ^began} = only(ctx)

    # Five minutes in one command, which writes nothing.
    later(ctx, 60)
    lapsed(ctx)
    later(ctx, 240)
    assert %{updated_at: ^began, activity: "open_elsewhere"} = only(ctx)
    wrote(ctx, working)
    last = now(ctx)
    assert %{updated_at: ^began} = only(ctx)

    # It returns to its prompt, and the work has ended: its last write opens no
    # minute more.
    later(ctx, 5)
    assert [_] = read.(%{"native-1" => :quiet})
    assert %{updated_at: ^last, activity: "idle", restriction: "held_elsewhere"} = only(ctx)
  end

  # Reads of the list can overlap, as a scan's does with one a terminal's end
  # asked for, and the one that began first can be taken in last.
  test "a list read before the newest one taken in moves no hold", ctx do
    read = fn live, read_at -> operation(ctx, {:holders, ctx.source, live, read_at}) end
    later(ctx, 60)
    assert {:ok, [_]} = read.(%{"native-1" => :quiet}, now(ctx) - 30)
    assert {:ok, [_]} = read.(%{}, now(ctx) - 10)
    before = page(ctx)
    assert {:error, :older_list} = read.(%{"native-1" => :quiet}, now(ctx) - 20)
    assert %{holder: "idle"} = only(ctx)

    # Neither does a look at its file that goes by such a list.
    look = %{holder: "external", quiet: true, listed_at: now(ctx) - 20, title: "Count the pears"}
    seen(ctx, look)
    assert %{holder: "idle", title: "Count the pears"} = only(ctx)
    refute page(ctx) == before

    # The same second is no older, and a clock set back leaves no list too old.
    assert {:ok, [_]} = read.(%{"native-1" => :quiet}, now(ctx) - 10)
    later(ctx, -3_600)
    assert {:ok, [_]} = read.(%{}, now(ctx))
  end

  # A turn shorter than the time between two reads of the list is over before
  # one names it, and only the write told of it.
  test "a session at its prompt again is idle once the list says so, whatever it wrote", ctx do
    read = fn live, read_at -> catalog(ctx, {:holders, ctx.source, live, read_at}) end
    assert [_] = read.(%{"native-1" => :quiet}, now(ctx))
    later(ctx, 30)
    assert 1 = wrote(ctx, %{holder: nil})
    wrote_at = now(ctx)
    assert %{activity: "open_elsewhere", holder: "external"} = only(ctx)

    # A list from before that write says nothing of it.
    assert [] = read.(%{"native-1" => :quiet}, wrote_at - 1)
    assert %{activity: "open_elsewhere"} = only(ctx)

    before = page(ctx)
    later(ctx, 3)
    assert [_] = read.(%{"native-1" => :quiet}, now(ctx))
    assert %{updated_at: ^wrote_at, activity: "idle", holder: "external"} = only(ctx)
    {now, _} = page(ctx)
    assert {:named, ^now, _} = caught_up(ctx, before)
    assert [] = read.(%{"native-1" => :quiet}, now(ctx))

    # Its next stretch of work shows as it writes.
    later(ctx, 30)
    assert 1 = wrote(ctx, %{holder: nil})
    assert %{activity: "open_elsewhere", holder: "external"} = only(ctx)
  end

  test "work the live list ends long after its last write takes that write's time", ctx do
    assert 1 = wrote(ctx, %{holder: "external"})
    later(ctx, 30)
    wrote(ctx, %{holder: "external"})
    last = now(ctx)
    later(ctx, 60)
    lapsed(ctx)
    later(ctx, 60)
    assert %{updated_at: began, activity: "open_elsewhere"} = only(ctx)
    assert began == last - 30
    assert [_] = catalog(ctx, {:holders, ctx.source, %{}, now(ctx)})
    assert %{updated_at: ^last, activity: "idle"} = only(ctx)
  end

  # Ten minutes of another app's work, whose last write is the time returned.
  defp worked(ctx, fields \\ %{}) do
    assert 1 = wrote(ctx, fields)
    began = now(ctx)

    for _ <- 1..20 do
      later(ctx, 30)
      wrote(ctx, fields)
    end

    assert %{updated_at: ^began} = only(ctx)
    now(ctx)
  end

  test "work that ended while the engine was off takes its last write as it starts", ctx do
    last = worked(ctx)
    :ok = stop_supervised(:store)
    later(ctx, 3_600)
    ctx = started(ctx)
    before = page(ctx)
    assert %{revision: revision} = only(ctx)
    assert [%{changed: 1}] = catalog(ctx, {:settle, now(ctx)})
    assert %{updated_at: ^last, activity: "idle", revision: ^revision} = only(ctx)
    assert {:named, held, _cursor} = caught_up(ctx, before)
    assert held == elem(page(ctx), 0)
    assert [] = catalog(ctx, {:settle, now(ctx)})
  end

  test "a start settles no session at work, nor one whose last minute is still open", ctx do
    worked(ctx)
    later(ctx, 59)
    assert [] = catalog(ctx, {:settle, now(ctx)})
    catalog(ctx, {:holders, ctx.source, %{"native-1" => :working}, now(ctx)})
    later(ctx, 3_600)
    assert [] = catalog(ctx, {:settle, now(ctx)})
  end

  test "a name the owner gives a session leaves the end of its work its last write", ctx do
    last = worked(ctx)
    later(ctx, 20)
    learns(ctx, :named, fn -> named(ctx) end)
    assert %{updated_at: ^last, activity: "idle"} = only(ctx)
    later(ctx, 60)
    assert [] = lapsed(ctx)
    assert %{updated_at: ^last} = only(ctx)
  end

  test "a name the owner gives a session Claude Code works in moves it nowhere", ctx do
    working = %{holder: "external"}
    worked(ctx, working)
    %{updated_at: began} = only(ctx)
    named(ctx)
    later(ctx, 30)
    wrote(ctx, working)
    assert %{updated_at: ^began, activity: "open_elsewhere"} = only(ctx)
  end

  defp named(ctx) do
    task = task(ctx)
    :ok = operation(ctx, {:renaming, ctx.source, task.task_id, 0})
  end

  test "work another app starts just after a name was given starts as it is found", ctx do
    named(ctx)
    later(ctx, 1)
    began = now(ctx)
    assert 1 = wrote(ctx, %{holder: "external", listed_at: began})
    assert %{updated_at: ^began, activity: "open_elsewhere"} = only(ctx)
    later(ctx, 30)
    wrote(ctx, %{holder: "external", listed_at: now(ctx)})
    assert %{updated_at: ^began} = only(ctx)
  end

  # The name's record has no date, and Claude Code's list can name the very
  # process that writes it.
  test "a name on its way to the CLI moves its session nowhere", ctx do
    before = only(ctx)
    :ok = operation(ctx, {:renaming, ctx.source, before.task_id, 30})
    later(ctx, 2)
    look = %{holder: "external", written_at: now(ctx), listed_at: now(ctx), source_path: "/named"}
    seen(ctx, look)
    assert %{updated_at: at, activity: "idle", holder: "idle"} = only(ctx)
    assert at == before.updated_at
    named(ctx)
    later(ctx, 3)
    assert [] = catalog(ctx, {:holders, ctx.source, %{}, now(ctx)})
    assert %{updated_at: ^at, activity: "idle"} = only(ctx)
  end

  test "a name given as a turn begins leaves the row's time to that turn", ctx do
    later(ctx, System.os_time(:second) - @now + 3_600)
    worked(ctx)
    running(ctx)
    %{updated_at: at, activity: "running"} = only(ctx)
    named(ctx)
    assert %{updated_at: ^at, activity: "running"} = only(ctx)
  end

  test "a write first seen after its minute, however soon after the last one", ctx do
    learns(ctx, :named, fn -> assert 1 = seen(ctx, %{updated_at: @now - 570}) end)
    assert %{updated_at: at, activity: "idle"} = only(ctx)
    assert at == @now - 570
  end

  # Opening a session writes records with no date, so its newest dated one
  # can be from long before the work a look finds.
  test "work a look at the file finds first starts as it is found", ctx do
    assert 1 = seen(ctx, %{holder: "external", source_path: "/reopened"})
    assert [] = catalog(ctx, {:holders, ctx.source, %{"native-1" => :working}, now(ctx)})
    began = now(ctx)
    assert %{updated_at: ^began, activity: "open_elsewhere"} = only(ctx)
    later(ctx, 30)
    wrote(ctx, %{holder: "external"})
    assert %{updated_at: ^began} = only(ctx)
  end

  test "a list read before the last minute ended and taken in after it ends the work", ctx do
    last = worked(ctx, %{holder: "external"})
    later(ctx, 58)
    read_at = now(ctx)
    later(ctx, 2)
    assert [%{changed: 1}] = lapsed(ctx)
    later(ctx, 1)
    assert [_] = catalog(ctx, {:holders, ctx.source, %{}, read_at})
    assert %{updated_at: ^last, activity: "idle"} = only(ctx)
  end

  # A refused turn says that another app has the session, and not whether it
  # works there, so until a lock and a turn do, its writes say so.
  test "a Codex session another app was found to hold moves with each stretch of work", ctx do
    s = %{ctx.source | vendor: "codex"}
    catalog(ctx, {:activate, s})
    row = %{agent: "codex", native_id: "native-2", title: "Prune the pears"}
    codex = Map.merge(row, %{holder: "external", quiet: true})
    assert 1 = wrote(%{ctx | source: s}, codex)
    began = now(ctx)
    later(ctx, 30)
    assert 0 = wrote(%{ctx | source: s}, %{codex | holder: nil})
    {rows, _cursor} = page(ctx)
    assert %{updated_at: ^began} = titled(rows, "Prune the pears")
    later(ctx, 60)
    assert [%{changed: 1}] = lapsed(ctx)
    {rows, _cursor} = page(ctx)
    assert titled(rows, "Prune the pears").updated_at == began + 30
    later(ctx, 3_600)
    assert 1 = wrote(%{ctx | source: s}, %{codex | holder: nil})
    {rows, _cursor} = page(ctx)
    assert titled(rows, "Prune the pears").updated_at == now(ctx)
  end

  # Codex says when the turn is over, so nothing it wrote by then keeps the
  # session open elsewhere for a minute more, whenever that write is read.
  test "a Codex session whose turn in another app is seen to end is idle from then on", ctx do
    s = %{ctx.source | vendor: "codex"}
    catalog(ctx, {:activate, s})
    codex = %{ctx | source: s}
    row = %{agent: "codex", native_id: "native-2", title: "Prune the pears"}
    held = fn live -> catalog(ctx, {:holders, s, live, now(ctx)}) end
    pears = fn -> ctx |> page() |> elem(0) |> titled("Prune the pears") end
    assert 1 = wrote(codex, row)

    # A turn of ten minutes, read as it starts and once it is over.
    later(ctx, 600)
    assert [_] = held.(%{"native-2" => :working})
    began = now(ctx)
    later(ctx, 600)
    assert [_] = held.(%{"native-2" => :quiet})
    assert %{updated_at: ^began, activity: "idle"} = pears.()
    assert 1 = seen(codex, Map.put(row, :updated_at, now(ctx) - 2))
    ended = now(ctx) - 2
    assert %{updated_at: ^ended, activity: "idle"} = pears.()

    # What is written there later is another stretch of work.
    later(ctx, 30)
    assert 1 = wrote(codex, row)
    assert %{activity: "open_elsewhere"} = pears.()
  end

  test "the end of such a minute while the engine was off", ctx do
    assert 1 = seen(ctx, %{updated_at: @now - 10})
    before = page(ctx)
    :ok = stop_supervised(:store)
    later(ctx, 50)
    ctx = started(ctx)
    {now, _} = page(ctx)
    assert now != elem(before, 0)
    assert {:named, ^now, _} = caught_up(ctx, before)
  end

  # `INDEXED BY` holds each to its index: without it the read fails instead
  # of walking every session, or every turn of one.
  test "no answer to an app that is current walks the list, and no page of it the rows after",
       ctx do
    task = task(ctx)
    {_held, cursor} = page(ctx)
    turns = {:turns, Map.put(task, :agent, "claude"), [%{turn_ref: "prompt-1", model: nil}]}
    changes = {:changes, ctx.source, cursor, 50}
    lapse = {:lapse, @now, @now + 60}
    for read <- [turns, changes, lapse], do: assert({:ok, _} = operation(ctx, read))

    page = {:list, ctx.source, %{}}
    waiting = {:list, ctx.source, %{filter: "attention"}}
    for read <- [page, waiting], do: assert({:ok, _} = operation(ctx, read))

    stored(
      ctx,
      "DROP INDEX coding_written; DROP INDEX coding_turn_ends; DROP INDEX coding_listed;"
    )

    for read <- [turns, changes, lapse, page], do: assert({:error, _} = operation(ctx, read))
    assert {:ok, _} = operation(ctx, waiting)
    stored(ctx, "DROP INDEX coding_live;")
    assert {:error, _} = operation(ctx, waiting)
  end

  test "a session that changed as its minute ended comes once", ctx do
    assert 1 = seen(ctx, %{updated_at: @now - 10})
    {_held, cursor} = page(ctx)
    later(ctx, 50)
    assert 1 = seen(ctx, %{updated_at: @now - 10, title: "Count the pears"})
    read = {:changes, ctx.source, cursor, 50}
    assert %{rows: [%{title: "Count the pears"}], more: false} = catalog(ctx, read)
  end

  test "what the agent writes while Fermix runs its turn", ctx do
    running(ctx)
    stored(ctx, "UPDATE coding_threads SET observed_at=#{@now - 100};")
    before = page(ctx)
    assert 0 = seen(ctx, %{updated_at: @now, quiet: true})
    {now, _} = page(ctx)
    assert now == elem(before, 0)
    assert {:named, ^now, cursor} = caught_up(ctx, before)
    assert cursor == elem(before, 1)
  end

  test "ended minutes follow the recorded changes, each session once", ctx do
    for n <- 2..4, do: assert(1 = seen(ctx, %{native_id: "native-#{n}", updated_at: @now - 10}))
    {held, cursor} = page(ctx)
    later(ctx, 50)
    assert 1 = seen(ctx, %{native_id: "native-1", title: "Count the pears"})
    {now, _} = page(ctx)

    read = fn cursor -> catalog(ctx, {:changes, ctx.source, cursor, 3}) end
    assert %{rows: [first, _, _], more: true, change_cursor: middle} = read.(cursor)
    assert first.title == "Count the pears"
    assert %{rows: rows, more: false, change_cursor: last} = read.(middle)
    assert Map.merge(held, shown([first | rows])) == now
    assert length(rows) == 3
    assert %{rows: [], more: false, change_cursor: ^last} = read.(last)

    # More than one page holds is a new list, never the same page again.
    one = {:catalog, {:changes, ctx.source, middle, 1}}
    assert {:error, :stale_page} = MachineStore.operation(one, server: ctx.store)
  end

  # The rows an app kept over an update that adds a field do not have it, and no
  # change would tell it of a session nobody touches.
  test "a cursor from before a row gained a field asks for the list again", ctx do
    {_rows, cursor} = page(ctx)
    raw = Base.url_decode64!(cursor, padding: false)
    place = binary_part(raw, 0, byte_size(raw) - 32)
    secret = secret(ctx)

    sealed = fn fields ->
      kept = [:home, :owner, :executor_id, :binding_revision, :actor, :generation]
      reader = Map.take(ctx.source, kept)
      key = Protocol.digest(Map.merge(reader, %{scope: "row_changes", fields: fields}))

      Base.url_encode64(place <> :crypto.mac(:hmac, :sha256, secret, [key, place]),
        padding: false
      )
    end

    assert sealed.(Protocol.row_fields()) == cursor
    assert "automated" in Protocol.row_fields()
    before = {:changes, ctx.source, sealed.(Protocol.row_fields() -- ["automated"]), 50}
    assert {:error, :stale_page} = operation(ctx, before)
    assert {:ok, %{rows: []}} = operation(ctx, {:changes, ctx.source, cursor, 50})
  end

  test "a clock set back since the page was read", ctx do
    {_rows, cursor} = page(ctx)
    later(ctx, -1)
    changes = {:catalog, {:changes, ctx.source, cursor, 50}}
    assert {:error, :stale_page} = MachineStore.operation(changes, server: ctx.store)
  end

  test "a write of Fermix's own long after its turn, and the end of its process", ctx do
    kept(ctx, @now - 100)
    late = %{native_turn: "prompt-1", holder: nil, updated_at: @now - 10}
    learns(ctx, :named, fn -> assert seen(ctx, late) == 1 end)
    assert %{activity: "open_elsewhere"} = only(ctx)

    learns(ctx, :named, fn ->
      :released = machine(ctx, {:reaped, task(ctx).thread_id, "lease", "worker", 4242})
    end)

    assert %{activity: "idle"} = only(ctx)
  end

  test "a process seen gone after the minute its write opened", ctx do
    kept(ctx, @now - 100)
    assert 1 = seen(ctx, %{native_turn: "prompt-1", holder: nil, updated_at: @now - 10})

    learns(ctx, :named, fn ->
      later(ctx, 60)
      :released = machine(ctx, {:reaped, task(ctx).thread_id, "lease", "worker", 4242})
    end)
  end

  test "a file put back as it was after the minute its last write opened", ctx do
    assert 1 = seen(ctx, %{updated_at: @now - 10})

    learns(ctx, :named, fn ->
      later(ctx, 60)
      assert seen(ctx, %{updated_at: 5}) == 1
    end)
  end

  test "a model's name, and the name no longer kept", ctx do
    name = {:model_labels, "claude", %{"native_model" => "Opus"}}
    learns(ctx, :named, fn -> assert catalog(ctx, name) == 1 end)
    assert %{model_label: "Opus"} = only(ctx)
    later(ctx, 1)
    others = Map.new(1..1_000, &{"other-#{&1}", "Other #{&1}"})
    learns(ctx, :named, fn -> assert catalog(ctx, {:model_labels, "claude", others}) == 1 end)
    assert %{model_label: "native_model"} = only(ctx)
  end

  test "an agent taken away here, and set up again", ctx do
    learns(ctx, :read_again, fn -> catalog(ctx, {:revoke, ctx.source}) end)
    assert {rows, _} = page(ctx)
    assert rows == %{}
    learns(ctx, :read_again, fn -> catalog(ctx, {:activate, ctx.source}) end)
    assert %{title: "Count the apples"} = only(ctx)
  end

  test "an agent's program gone, and found again", ctx do
    learns(ctx, :read_again, fn -> catalog(ctx, {:pause, ctx.source, :missing}) end)
    assert %{restriction: "missing_cli"} = only(ctx)
    learns(ctx, :read_again, fn -> catalog(ctx, {:activate, ctx.source}) end)
  end

  test "a folder's access", ctx do
    learns(ctx, :read_again, fn -> catalog(ctx, {:ungrant, ctx.source, "folder", 2}) end)
    learns(ctx, :read_again, fn -> catalog(ctx, {:grant, ctx.source, "folder", 3}) end)
  end

  test "a turn that begins and ends, a hold, a name, a pin and what Git says", ctx do
    s = ctx.source
    git = %{branch: "main", commit: "0a1b2c3", changed: 1, worktree: nil}
    learns(ctx, :named, fn -> send(self(), {:turn, running(ctx)}) end)
    assert_received {:turn, %{task_id: id} = r}
    learns(ctx, :named, fn -> machine(ctx, {:turn, {:settle, r, "completed", :release}}) end)
    gone = {:reaped, r.thread_id, "lease", "worker", 4242}
    learns(ctx, :named, fn -> :freed = machine(ctx, gone) end)

    learns(ctx, :named, fn -> catalog(ctx, {:holders, s, %{"native-1" => :working}, @now * 2}) end)

    learns(ctx, :named, fn -> catalog(ctx, {:holders, s, %{"native-1" => :quiet}, @now * 2}) end)
    change = &%{"task_id" => id, "expected_rev" => task(ctx).revision, &1 => &2}
    learns(ctx, :named, fn -> catalog(ctx, {:update, s, change.("title", "Orchard")}) end)
    learns(ctx, :named, fn -> catalog(ctx, {:update, s, change.("pinned", true)}) end)
    learns(ctx, :named, fn -> catalog(ctx, {:git, s, id, git}) end)
    learns(ctx, :named, fn -> catalog(ctx, {:forget, s, id, task(ctx).revision}) end)
  end
end
