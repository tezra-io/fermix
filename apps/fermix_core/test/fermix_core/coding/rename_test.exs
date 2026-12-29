defmodule FermixCore.Coding.RenameTest do
  @moduledoc """
  The owner's rename of a session (`coding_update` with a `title`) through
  the real executor and worker: the CLI's own session takes the name first,
  through a scripted Claude Code or Codex that records every frame it reads,
  and only then is the title the owner's.

  Not async: a refusal is asserted logged exactly once, and a title still
  being made not at all, and another module's log would land in the capture.
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.Repair
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.ClaudeRequests
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.SafeRm
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]

  @session CodingDriver.claude_session()
  @thread "019b2c3d-4e5f-7a6b-8c9d-0e1f2a3b4c5d"
  # What a refusing CLI says: the CLI's words, never Fermix's or its log's.
  @claude_refusal "rename_session: title must be non-empty"
  @codex_refusal "thread 019b2c3d is unknown here"

  setup do
    root = SafeRm.make_tmp_dir!("coding-rename")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    project = Path.join(root, "work")
    File.mkdir_p!(Path.join(project, ".git"))
    private = Path.join(root, "private")
    File.mkdir_p!(private)
    # The CLIs' own home, outside the folders Code lists.
    host = SafeRm.make_tmp_dir!("coding-rename-host")
    on_exit(fn -> SafeRm.rm_rf!(host) end)
    ledger = SafeRm.make_tmp_dir!("coding-rename-store")
    on_exit(fn -> SafeRm.rm_rf!(ledger) end)

    store =
      start_supervised!({MachineStore, name: nil, path: MachineStore.path(ledger), open?: true})

    repo =
      start_supervised!(
        {Repo,
         name: nil,
         enabled: true,
         coding_store: store,
         database_path: Path.join(private, "home.db")}
      )

    runtime = CodingDriver.options()

    index =
      start_supervised!(
        {Index,
         name: nil,
         store: store,
         repo: repo,
         registry: runtime[:registry],
         watch: fn _ -> {:ok, []} end,
         profile_mark: fn _ -> :fixture end,
         scan: fn _, _, _ -> {:ok, %{changed: 0, cursor: nil}} end,
         enabled?: fn -> true end}
      )

    check = fn v, _ -> %{vendor: v, account_id: "userA", ready: true, state: :ready} end

    for {name, script} <- [{"claude", claude_cli()}, {"codex", codex_cli()}] do
      File.write!(Path.join(host, name), script)
      File.chmod!(Path.join(host, name), 0o700)
    end

    File.write!(Path.join(host, "owners"), "none")
    File.write!(Path.join(host, "answer"), "take")

    # The scripted CLIs are the only ones a rename can find.
    vendor = [
      home: host,
      user: "fixture",
      path: "/bin:/usr/bin",
      claude_config_dir: Path.join(host, ".claude"),
      codex_home: Path.join(host, ".codex"),
      find_executable: fn name ->
        file = Path.join(host, name)
        if File.exists?(file), do: file
      end
    ]

    opts =
      runtime ++
        [
          repo: repo,
          index: index,
          check: check,
          passive: check,
          vendor_opts: vendor,
          computer_name: "Lab",
          always_on?: false,
          enabled?: fn -> true end,
          computers: fn -> {:ok, []} end,
          os_home: root,
          home: private,
          protected: []
        ]

    who = %{device: "phone", client: :phone, role: :primary, owner: "main", caller: :independent}
    assert {:ok, s, _} = Service.open(who, opts)
    assert {:ok, _} = Service.call(s, request(s, "continue", %{"expected_rev" => 0}))
    {:ok, _} = Registry.register(opts[:registry], {:index, s.home, s.owner}, s.device)

    assert {:ok, %{"folders" => [%{"folder_id" => folder, "revision" => rev}]}} =
             Service.call(s, request(s, "folders"))

    grant = request(s, "grant", %{"folder_id" => folder, "expected_rev" => rev})
    assert {:ok, _} = Service.call(s, grant)
    %{s: s, project: project, host: host, store: store, folder: folder, ledger: ledger}
  end

  # Claude Code as Fermix drives it: `agents` lists the session as `owners`
  # says another process holds it; any other start records its arguments
  # and each frame it reads, answers initialize, then answers rename_session
  # as `answer` says. Taking the name, it appends the name to the session's
  # transcript and reports its title change, as Claude Code does.
  defp claude_cli do
    ~S"""
    #!/bin/sh
    set -eu
    if [ "$1" = agents ]; then
      case "$(cat "$HOME/owners")" in
        none) printf '[]\n';;
        quiet) printf '[{"sessionId":"SESSION","status":"idle","pid":99}]\n';;
        busy) printf '[{"sessionId":"SESSION","status":"busy","pid":99}]\n';;
      esac
      exit 0
    fi
    printf '%s\n' "$*" >> "$HOME/launches"
    printf '%s' "${DISABLE_TELEMETRY-}" > "$HOME/telemetry-off"
    IFS= read -r init
    printf '%s\n' "$init" >> "$HOME/frames"
    req=$(printf '%s' "$init" | sed -E 's/.*"request_id":"([^"]+)".*/\1/')
    printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{"current_permission_mode":"default","claude_code_version":"2.1.353"}}}\n' "$req"
    IFS= read -r rename
    printf '%s\n' "$rename" >> "$HOME/frames"
    req=$(printf '%s' "$rename" | sed -E 's/.*"request_id":"([^"]+)".*/\1/')
    case "$(cat "$HOME/answer")" in
      refuse) printf '{"type":"control_response","response":{"subtype":"error","request_id":"%s","error":"REFUSAL"}}\n' "$req";;
      *)
        title=$(printf '%s' "$rename" | sed -E 's/.*"title":"([^"]+)".*/\1/')
        printf '{"type":"custom-title","customTitle":"%s","sessionId":"SESSION"}\n' "$title" >> "$HOME/.claude/projects/work/SESSION.jsonl"
        printf '{"type":"system","subtype":"session_title_changed","session_id":"SESSION"}\n'
        printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s"}}\n' "$req";;
    esac
    IFS= read -r more || exit 0
    """
    |> String.replace("SESSION", @session)
    |> String.replace("REFUSAL", @claude_refusal)
  end

  # Codex's app-server: each start is counted in `app-servers`, each frame
  # recorded, and thread/name/set answered as `answer` says.
  defp codex_cli do
    ~S"""
    #!/bin/sh
    set -eu
    [ "$1" = app-server ]
    printf 'started\n' >> "$HOME/app-servers"
    while IFS= read -r line; do
      printf '%s\n' "$line" >> "$HOME/frames"
      id=$(printf '%s\n' "$line" | sed -n 's/^.*"id":\([0-9][0-9]*\).*$/\1/p')
      case "$line" in
        *'"method":"initialized"'*) ;;
        *'"method":"initialize"'*)
          printf '{"id":%s,"result":{"userAgent":"fermix/0.179.0"}}\n' "$id" ;;
        *'"method":"thread/name/set"'*)
          if [ "$(cat "$HOME/answer")" = refuse ]; then
            printf '{"id":%s,"error":{"code":-32600,"message":"REFUSAL"}}\n' "$id"
          else
            printf '{"method":"thread/name/updated","params":{"threadId":"THREAD"}}\n'
            printf '{"id":%s,"result":{}}\n' "$id"
          fi ;;
      esac
    done
    """
    |> String.replace("REFUSAL", @codex_refusal)
    |> String.replace("THREAD", @thread)
  end

  # A session of `agent` Fermix did not start, titled "Totals", listed with
  # native session `native` and `hold`; a Claude Code one has its
  # transcript. Returns its task ID.
  defp listed(ctx, agent, native, hold \\ %{holder: "idle", quiet: false}) do
    {:ok, rows} = MachineStore.operation({:catalog, :sources}, server: ctx.store)
    source = Enum.find(rows, &(&1.vendor == agent))
    {:ok, folder} = Folders.folder(ctx.project, source, ctx.s.opts)
    fields = %{native_id: native, agent: agent, source: "cli", title: "Totals", updated_at: 1}
    record = folder |> Map.merge(fields) |> Map.merge(hold) |> transcript(ctx)
    page = {:catalog, {:page, source, [record], nil, :complete}}
    assert {:ok, 1} = MachineStore.operation(page, server: ctx.store)
    assert {:ok, %{"rows" => rows}} = Service.call(ctx.s, request(ctx.s, "list"))
    Enum.find(rows, &(&1["agent"] == agent))["task_id"]
  end

  defp transcript(%{agent: "claude", native_id: id, cwd: cwd} = record, ctx),
    do: Map.put(record, :source_path, write_transcript(ctx, id, cwd))

  defp transcript(record, _ctx), do: record

  defp write_transcript(ctx, id, cwd) do
    path = Path.join([ctx.host, ".claude", "projects", "work", id <> ".jsonl"])
    File.mkdir_p!(Path.dirname(path))
    row = %{type: "user", sessionId: id, uuid: "u1", cwd: cwd, message: %{content: "Count"}}
    File.write!(path, [Jason.encode!(row), "\n"])
    path
  end

  defp detail(ctx, id) do
    assert {:ok, view} = Service.call(ctx.s, request(ctx.s, "open", %{"task_id" => id}))
    view
  end

  # The task as the store holds it, native session included.
  defp stored(ctx, id) do
    assert {:ok, task} = MachineStore.operation({:catalog, {:open, ctx.s, id}}, server: ctx.store)
    task
  end

  defp update(s, ctx, id, fields) do
    rev = stored(ctx, id).revision
    fields = Map.merge(%{"task_id" => id, "expected_rev" => rev}, fields)
    Service.call(s, request(s, "update", fields))
  end

  defp rename(ctx, id, title), do: update(ctx.s, ctx, id, %{"title" => title})

  defp frames(ctx) do
    ctx.host
    |> Path.join("frames")
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  defp launches(ctx),
    do: ctx.host |> Path.join("launches") |> File.read!() |> String.split("\n", trim: true)

  defp started?(ctx, name), do: File.exists?(Path.join(ctx.host, name))

  test "a Claude rename names the CLI's own session first, then the title is the owner's", ctx do
    id = listed(ctx, "claude", @session)
    before = stored(ctx, id)

    assert {:ok, %{"task_id" => ^id, "revision" => rev}} = rename(ctx, id, "Apple count")
    assert rev == before.revision + 1

    assert [
             %{"type" => "control_request", "request" => %{"subtype" => "initialize"}},
             %{
               "type" => "control_request",
               "request" => %{"subtype" => "rename_session", "title" => "Apple count"} = asked
             }
           ] = frames(ctx)

    # Only the title: the session is the one the CLI resumed.
    assert Enum.sort(Map.keys(asked)) == ~w(subtype title)
    assert [launch] = launches(ctx)
    assert launch =~ "--resume #{@session}"
    refute launch =~ "--no-session-persistence"
    refute launch =~ "--replay-user-messages"
    assert %{"title" => "Apple count"} = detail(ctx, id)
  end

  test "a Claude session that ran with telemetry off is renamed with it off", ctx do
    id = listed(ctx, "claude", @session)
    file = Path.join([ctx.host, ".claude", "projects", "work", @session <> ".jsonl"])

    for {flags, title, said} <- [{:off, "Pear count", "1"}, {:on, "Plum count", ""}] do
      ClaudeRequests.append!(file, ClaudeRequests.rows(flags))
      assert {:ok, _} = rename(ctx, id, title)
      assert File.read!(Path.join(ctx.host, "telemetry-off")) == said
    end
  end

  test "a Codex rename names the thread by its own ID, with the title", ctx do
    id = listed(ctx, "codex", @thread)
    assert {:ok, %{"task_id" => ^id}} = rename(ctx, id, "Plum count")

    assert [
             %{"method" => "initialize"},
             %{"method" => "initialized"},
             %{
               "method" => "thread/name/set",
               "params" => %{"threadId" => @thread, "name" => "Plum count"}
             }
           ] = frames(ctx)

    assert %{"title" => "Plum count"} = detail(ctx, id)
  end

  # Codex takes a name for a thread another process has: the owner names a
  # session left open in a terminal here too.
  test "a Codex session another app has open at its prompt takes the rename, and stays open there",
       ctx do
    id = listed(ctx, "codex", @thread)
    {:ok, rows} = MachineStore.operation({:catalog, :sources}, server: ctx.store)
    source = Enum.find(rows, &(&1.vendor == "codex"))
    live = {:holders, source, %{@thread => :quiet}, System.os_time(:second) + 60}
    assert {:ok, [^id]} = MachineStore.operation({:catalog, live}, server: ctx.store)
    assert %{"restriction" => "held_elsewhere"} = detail(ctx, id)
    assert {:ok, %{"task_id" => ^id}} = rename(ctx, id, "Plum count")
    assert %{"title" => "Plum count", "restriction" => "held_elsewhere"} = detail(ctx, id)
  end

  test "a CLI that refuses the name leaves the title as it was, logged once in Fermix's words",
       ctx do
    File.write!(Path.join(ctx.host, "answer"), "refuse")

    for {agent, native, words} <- [
          {"claude", @session, @claude_refusal},
          {"codex", @thread, @codex_refusal}
        ] do
      id = listed(ctx, agent, native)
      before = stored(ctx, id)

      log =
        capture_log(fn ->
          assert {:error, :rename_refused} = rename(ctx, id, "Pear count")
        end)

      assert [line] = for(l <- String.split(log, "\n"), l =~ "Code rename for #{agent}", do: l)
      assert line =~ "failed at rename" and line =~ ~r/after \d+ ms, so it reads rename_refused/
      refute line =~ words
      after_refusal = stored(ctx, id)
      assert {after_refusal.title, after_refusal.revision} == {"Totals", before.revision}
    end
  end

  test "a Claude session another app works in refuses the rename before any CLI starts", ctx do
    id = listed(ctx, "claude", @session, %{holder: "external", quiet: false})
    assert {:error, :external_writer} = rename(ctx, id, "Fig count")
    refute started?(ctx, "launches")
    assert %{title: "Totals"} = stored(ctx, id)
  end

  test "a Claude session Claude Code lists at work in another app refuses the rename", ctx do
    id = listed(ctx, "claude", @session)
    File.write!(Path.join(ctx.host, "owners"), "busy")
    assert {:error, :external_writer} = rename(ctx, id, "Fig count")
    refute started?(ctx, "launches")
    assert %{title: "Totals"} = stored(ctx, id)
  end

  test "a Claude session another app holds at its prompt takes the rename", ctx do
    File.write!(Path.join(ctx.host, "owners"), "quiet")
    id = listed(ctx, "claude", @session, %{holder: "external", quiet: true})
    assert %{"restriction" => "held_elsewhere"} = detail(ctx, id)
    assert {:ok, _} = rename(ctx, id, "Quince count")
    assert [_initialize, %{"request" => %{"title" => "Quince count"}}] = frames(ctx)
    assert %{title: "Quince count"} = stored(ctx, id)
  end

  test "a pin, an archive or a grouping starts no CLI", ctx do
    claude = listed(ctx, "claude", @session)
    codex = listed(ctx, "codex", @thread)

    for id <- [claude, codex],
        change <- [%{"pinned" => true}, %{"archived" => true}, %{"ungrouped" => true}] do
      assert {:ok, _} = update(ctx.s, ctx, id, change)
    end

    refute started?(ctx, "launches")
    refute started?(ctx, "app-servers")
    assert %{title: "Totals"} = stored(ctx, claude)
    assert %{title: "Totals"} = stored(ctx, codex)
  end

  test "a session with no native session yet is renamed in the store alone", ctx do
    # Its CLI ends before it names a thread.
    prepare = CodingDriver.provider("codex", [{:exit, 3}])
    s = %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, prepare)}

    turn = %{
      "text" => "Check the totals",
      "intent" => "start",
      "agent" => "codex",
      "folder_id" => ctx.folder,
      "expected_rev" => 0
    }

    assert {:ok, %{"task_id" => id}} = Service.call(s, request(s, "turn", turn))
    assert_receive {:coding_activity, _, ^id, :failed}, 15_000
    assert %{native_id: nil} = stored(ctx, id)

    assert {:ok, %{"task_id" => ^id}} = rename(ctx, id, "Grape count")
    refute started?(ctx, "app-servers")
    assert %{title: "Grape count"} = stored(ctx, id)
  end

  # Stands between Code and the real worker: each launch's mode goes to the
  # test, and the rename's own CLI (an `account` launch) waits for the
  # test's go. It hands on at most `left` requests.
  defp gate(_manager, _test, 0), do: :ok

  defp gate(manager, test, left) do
    receive do
      {:"$gen_call", _from, request} = call ->
        with {:launch, %{mode: mode}, _lease} <- request, do: held(test, mode)
        send(manager, call)
        gate(manager, test, left - 1)
    end
  end

  defp held(test, mode) do
    send(test, {:launched, self(), mode})

    if mode == "account" do
      receive do
        :go -> :ok
      after
        15_000 -> exit(:no_go)
      end
    end
  end

  defp gated(ctx, prepare) do
    test = self()
    worker = ctx.s.opts[:worker]
    gate = start_supervised!({Task, fn -> gate(worker, test, 16) end})
    {gate, %{ctx.s | opts: Keyword.merge(ctx.s.opts, worker: gate, prepare: prepare)}}
  end

  defp owner(s, id), do: Registry.lookup(s.opts[:active], {s.home, s.executor_id, s.owner, id})

  test "a Send while a Claude rename runs starts no turn beside it", ctx do
    id = listed(ctx, "claude", @session)
    {gate, s} = gated(ctx, &CodingDriver.prepare/3)
    naming = Task.async(fn -> update(s, ctx, id, %{"title" => "Lime count"}) end)
    assert_receive {:launched, ^gate, "account"}, 10_000

    rev = stored(ctx, id).revision
    send_now = %{"intent" => "continue", "task_id" => id, "expected_rev" => rev, "text" => "Go"}
    assert {:error, :turn_active} = Service.call(s, request(s, "turn", send_now))
    # The word's sentence holds for a rename as for a turn.
    assert Protocol.error("r", :turn_active).message =~ "rename"

    send(gate, :go)
    assert {:ok, %{"task_id" => ^id}} = Task.await(naming, 15_000)
    refute_received {:launched, ^gate, "interactive"}
    assert %{title: "Lime count"} = stored(ctx, id)
    # The rename let the task go once it ended.
    assert owner(s, id) == []
  end

  test "a Claude session Fermix keeps loaded unloads before its rename starts", ctx do
    result = %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => false,
      "session_id" => @session
    }

    resident = [:handshake, :started, {:frame, result}, {:read, "next"}]
    {gate, s} = gated(ctx, CodingDriver.provider("claude", resident))

    turn = %{
      "text" => "Check the totals",
      "intent" => "start",
      "agent" => "claude",
      "folder_id" => ctx.folder,
      "expected_rev" => 0
    }

    assert {:ok, %{"task_id" => id}} = Service.call(s, request(s, "turn", turn))
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert [{kept, _}] = owner(s, id)
    # The owner publishes the outcome before it takes its idle value: sync on it first.
    assert %{rest: {:idle, _}} = :sys.get_state(kept)
    ref = Process.monitor(kept)
    task = stored(ctx, id)
    assert task.native_id == @session
    write_transcript(ctx, @session, task.cwd)

    naming = Task.async(fn -> update(s, ctx, id, %{"title" => "Kiwi count"}) end)
    assert_receive {:launched, ^gate, "account"}, 10_000
    # The kept session's own process had ended before the rename's CLI asked to start.
    assert_received {:DOWN, ^ref, :process, ^kept, :normal}
    send(gate, :go)
    assert {:ok, %{"task_id" => ^id}} = Task.await(naming, 15_000)
    assert [_initialize, %{"request" => %{"title" => "Kiwi count"}}] = frames(ctx)
    assert %{title: "Kiwi count"} = stored(ctx, id)
  end

  test "a Codex rename leaves a session Fermix keeps loaded as it is", ctx do
    params = %{"threadId" => "thread-A", "turn" => %{"id" => "turn-A", "status" => "completed"}}
    done = %{"method" => "turn/completed", "params" => params}
    steps = [:handshake, :started, {:frame, done}, {:read, "next"}]
    s = %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, CodingDriver.provider("codex", steps))}

    turn = %{
      "text" => "Check the totals",
      "intent" => "start",
      "agent" => "codex",
      "folder_id" => ctx.folder,
      "expected_rev" => 0
    }

    assert {:ok, %{"task_id" => id}} = Service.call(s, request(s, "turn", turn))
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert [{kept, _}] = owner(s, id)
    assert %{rest: {:idle, _}} = :sys.get_state(kept)

    assert {:ok, _} = rename(ctx, id, "Melon count")

    assert [_, _, %{"method" => "thread/name/set", "params" => %{"threadId" => "thread-A"}}] =
             frames(ctx)

    assert %{rest: {:idle, _}} = :sys.get_state(kept)
    assert %{title: "Melon count"} = stored(ctx, id)
  end

  # Claude Code's own source on this computer, its transcripts in the
  # scripted CLI's home.
  defp claude_source(ctx) do
    {:ok, rows} = MachineStore.operation({:catalog, :sources}, server: ctx.store)
    source = Enum.find(rows, &(&1.vendor == "claude"))
    Map.put(source, :dir, Path.join([ctx.host, ".claude", "projects"]))
  end

  defp transcript_path(ctx),
    do: Path.join([ctx.host, ".claude", "projects", "work", @session <> ".jsonl"])

  # What the watcher does when the session's transcript changes.
  defp watched(ctx) do
    paths = MapSet.new([transcript_path(ctx)])
    assert {:ok, _} = Repair.run(claude_source(ctx), ctx.store, ctx.s.opts, paths, nil)
  end

  # The session as the list shows it.
  defp shown(ctx, id) do
    assert {:ok, %{"rows" => rows}} = Service.call(ctx.s, request(ctx.s, "list"))
    row = Enum.find(rows, &(&1["task_id"] == id))
    Map.take(row, ~w(title activity pinned revision updated_at))
  end

  # A row Claude Code appends when it takes a name, as the scripted CLI does.
  defp title_row(name),
    do: Jason.encode!(%{type: "custom-title", customTitle: name, sessionId: @session}) <> "\n"

  # A session whose transcript was last written an hour ago, as the watcher
  # read it then.
  defp settled(ctx) do
    id = listed(ctx, "claude", @session)
    File.touch!(transcript_path(ctx), System.os_time(:second) - 3600)
    watched(ctx)
    id
  end

  # A startup-file check in `state` on the folder of task `id`: "pending" as a
  # turn that changed its startup files leaves it, "watching" while one runs.
  defp review(ctx, id, state) do
    {:ok, conn} = Exqlite.Sqlite3.open(MachineStore.path(ctx.ledger))

    try do
      :ok = Exqlite.Sqlite3.execute(conn, "PRAGMA busy_timeout=10000")

      sql = """
      INSERT INTO coding_config_reviews(source,operation,directory,baseline,state,observed)
      VALUES('code','turn-0',?1,'{}',?2,CASE ?2 WHEN 'pending' THEN 'changed' END)
      """

      {:ok, statement} = Exqlite.Sqlite3.prepare(conn, sql)
      :ok = Exqlite.Sqlite3.bind(statement, [stored(ctx, id).root, state])
      :done = Exqlite.Sqlite3.step(conn, statement)
      :ok = Exqlite.Sqlite3.release(conn, statement)
    after
      :ok = Exqlite.Sqlite3.close(conn)
    end
  end

  test "a Claude rename waits, as a Send does, for startup files under review", ctx do
    id = listed(ctx, "claude", @session)
    review(ctx, id, "pending")

    send_now = %{
      "intent" => "continue",
      "task_id" => id,
      "expected_rev" => stored(ctx, id).revision
    }

    assert {:error, :vendor_config_changed} =
             Service.call(ctx.s, request(ctx.s, "turn", Map.put(send_now, "text", "Go")))

    assert {:error, :vendor_config_changed} = rename(ctx, id, "Fig count")
    refute started?(ctx, "launches")
    assert %{title: "Totals"} = stored(ctx, id)

    # Codex names a thread from an app-server outside the folder, which
    # loads none of its startup files.
    codex = listed(ctx, "codex", @thread)
    assert {:ok, _} = rename(ctx, codex, "Fig count")
    assert %{title: "Fig count"} = stored(ctx, codex)
  end

  test "a Claude rename goes on beside a turn in its folder, unless that turn changed a startup file",
       ctx do
    id = listed(ctx, "claude", @session)
    review(ctx, id, "watching")
    File.write!(Path.join(stored(ctx, id).root, ".mcp.json"), "{}")
    assert {:error, :vendor_config_changed} = rename(ctx, id, "Fig count")
    refute started?(ctx, "launches")
    SafeRm.rm!(Path.join(stored(ctx, id).root, ".mcp.json"))
    assert {:ok, _} = rename(ctx, id, "Fig count")
  end

  test "a name the CLI took is the owner's, whatever changed the session while it ran", ctx do
    id = settled(ctx)
    before = shown(ctx, id)
    {gate, s} = gated(ctx, &CodingDriver.prepare/3)
    naming = Task.async(fn -> update(s, ctx, id, %{"title" => "Lime count"}) end)
    assert_receive {:launched, ^gate, "account"}, 10_000

    # Claude Code's live list, read while the CLI runs, names the rename's
    # own process: it moves no hold.
    source = %{home: s.home, owner: s.owner, vendor: "claude"}
    live = {:holders, source, %{@session => :quiet}, now()}
    assert {:ok, []} = MachineStore.operation({:catalog, live}, server: ctx.store)
    # Another device pins the session, and the watcher reads the name the
    # CLI is writing: both move the revision.
    assert {:ok, _} = update(ctx.s, ctx, id, %{"pinned" => true})
    File.write!(transcript_path(ctx), title_row("Lime count"), [:append])
    watched(ctx)

    send(gate, :go)
    assert {:ok, %{"task_id" => ^id, "revision" => rev}} = Task.await(naming, 15_000)
    assert %{title: "Lime count", revision: ^rev} = stored(ctx, id)
    # Fermix's own write is not another app's: the session keeps its time.
    assert %{"activity" => "idle", "pinned" => true, "updated_at" => at} = shown(ctx, id)
    assert at == before["updated_at"]

    # The name is the owner's: the agent's next title does not replace it.
    File.write!(transcript_path(ctx), title_row("Agent count"), [:append])
    watched(ctx)
    assert %{title: "Lime count"} = stored(ctx, id)
  end

  test "the CLI's own write of the name reads as Fermix's, never another app's", ctx do
    id = settled(ctx)
    before = shown(ctx, id)
    assert {:ok, %{"revision" => rev}} = rename(ctx, id, "Apple count")
    assert File.read!(transcript_path(ctx)) =~ "Apple count"

    watched(ctx)
    after_watch = shown(ctx, id)

    assert after_watch == %{
             "title" => "Apple count",
             "activity" => "idle",
             "pinned" => false,
             "revision" => rev,
             "updated_at" => before["updated_at"]
           }
  end

  # A look at a changed file cannot say who holds the session. Its answer
  # after another app's write is the live list's, seconds later.
  test "the CLI's own write of the name leaves a free session free", ctx do
    id = settled(ctx)
    # The list as it is read a second later: that session is held by no one.
    free = {:catalog, {:holders, claude_source(ctx), %{}, now() + 1}}
    assert {:ok, [^id]} = MachineStore.operation(free, server: ctx.store)

    row = fn ->
      assert {:ok, %{"rows" => rows}} = Service.call(ctx.s, request(ctx.s, "list"))
      Enum.find(rows, &(&1["task_id"] == id))
    end

    assert %{"restriction" => nil} = row.()
    assert {:ok, _} = rename(ctx, id, "Apple count")
    watched(ctx)
    assert %{"restriction" => nil, "holder" => "idle", "allowed_actions" => actions} = row.()
    assert "turn" in actions

    # A write long after the name is another app's, and leaves it unsaid.
    File.touch!(transcript_path(ctx), now() + 60)
    watched(ctx)
    assert %{"restriction" => "verification_required"} = row.()
  end

  # A Claude session Fermix started, whose title Claude Code is still making
  # as its turn ends and which stays loaded, its transcript as the watcher
  # read it then. Returns its task ID and live owner.
  defp untitled(ctx) do
    result = %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => false,
      "session_id" => @session
    }

    steps = [:handshake, {:started, :unanswered}, {:frame, result}, {:read, "next"}]
    s = %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, CodingDriver.provider("claude", steps))}

    turn = %{
      "text" => "Check the totals",
      "intent" => "start",
      "agent" => "claude",
      "folder_id" => ctx.folder,
      "expected_rev" => 0
    }

    assert {:ok, %{"task_id" => id}} = Service.call(s, request(s, "turn", turn))
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert [{kept, _}] = owner(s, id)
    # The owner publishes the outcome before it takes its idle value: sync on it first.
    assert %{rest: {:idle, _}} = :sys.get_state(kept)

    # The session's own prompt, under the ID Fermix gave it.
    prompt = ctx.project |> Path.join("sent") |> File.read!() |> Jason.decode!()
    path = write_transcript(ctx, @session, stored(ctx, id).cwd)
    File.write!(path, String.replace(File.read!(path), ~s("u1"), Jason.encode!(prompt["uuid"])))
    watched(ctx)
    {id, kept}
  end

  # An `ai-title` row as Claude Code's terminal writes one, `later` seconds
  # from now, as the watcher reads it.
  defp agent_titles(ctx, title, later) do
    row = Jason.encode!(%{type: "ai-title", aiTitle: title, sessionId: @session}) <> "\n"
    File.write!(transcript_path(ctx), row, [:append])
    File.touch!(transcript_path(ctx), now() + later)
    watched(ctx)
  end

  test "a title Claude Code writes after its turn reaches the row of a session Fermix keeps loaded, as no other app's write",
       ctx do
    {id, kept} = untitled(ctx)
    before = shown(ctx, id)
    assert %{"title" => "Check the totals", "activity" => "idle"} = before

    # Long after the turn ended, where another app's write would show.
    agent_titles(ctx, "Totals check", 30)
    assert shown(ctx, id) == %{before | "title" => "Totals check"}
    assert %{rest: {:idle, _}} = :sys.get_state(kept)
  end

  test "a title Claude Code has yet to make when its turn ends is nothing to log", ctx do
    log =
      capture_log(fn ->
        {_id, kept} = untitled(ctx)
        send(self(), {:turn, :sys.get_state(kept).r.turn_id})
      end)

    assert_received {:turn, turn}
    assert log |> String.split("\n") |> Enum.filter(&(&1 =~ turn and &1 =~ ~r/name|title/)) == []
  end

  test "an owner's rename while Claude Code is still making the title wins over it", ctx do
    {id, kept} = untitled(ctx)
    ref = Process.monitor(kept)
    assert {:ok, _} = rename(ctx, id, "Kiwi count")
    assert_receive {:DOWN, ^ref, :process, ^kept, :normal}, 10_000
    assert [_initialize, %{"request" => %{"title" => "Kiwi count"}}] = frames(ctx)

    agent_titles(ctx, "Totals check", 0)
    assert %{title: "Kiwi count"} = stored(ctx, id)
  end

  defp now, do: System.os_time(:second)
end
