defmodule FermixCore.Coding.SourcesTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Sources
  alias FermixCore.Coding.Executor.Transcript
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Store.Inventory
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm
  import ExUnit.CaptureLog

  @id "1a2b3c4d-0001-4e5f-8a9b-0c1d2e3f4a01"
  setup do
    home = SafeRm.make_tmp_dir!("code-sources")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    project = Path.join(home, "checkout")
    dir = Path.join(home, ".claude/projects/a")
    File.mkdir_p!(dir)
    File.mkdir_p!(Path.join(project, ".git"))
    root = Path.dirname(dir)

    source = %{
      vendor: "claude",
      home: "h",
      owner: "owner",
      executor_id: "studio",
      account_id: "a",
      generation: "g",
      dir: root
    }

    opts = [os_home: home, home: Path.join(home, "private"), protected: []]
    %{project: project, transcript: Path.join(dir, @id <> ".jsonl"), source: source, opts: opts}
  end

  defp user(ctx),
    do:
      Jason.encode!(%{
        type: "user",
        sessionId: @id,
        cwd: ctx.project,
        message: %{content: "entire private prompt"}
      }) <> "\n"

  test "directory enumeration refuses an oversized page source without partial results or links",
       ctx do
    root = ctx.project
    File.write!(Path.join(root, "file"), "")
    assert {:error, :directory_too_large} = FermixNif.directory_names(root, 1)
    assert {:ok, names} = FermixNif.directory_names(root, 2)
    assert Enum.sort(names) == [".git", "file"]
    alias_path = Path.join(root, "alias")
    File.ln_s!(root, alias_path)
    assert {:error, _} = FermixNif.directory_names(alias_path, 10)
    assert {:error, :invalid_directory} = FermixNif.directory_names(root <> "\0other", 10)
    assert {:error, :enoent} = FermixNif.directory_names(Path.join(root, "gone"), 10)
  end

  test "a page inside a Claude project cannot skip a project with a shared prefix", ctx do
    expected =
      for n <- 1..52 do
        project = if n == 52, do: "-work-fermix-macos", else: "-work-fermix"
        dir = Path.join(ctx.source.dir, project)
        File.mkdir_p!(dir)
        id = "11111111-2222-4333-8444-" <> String.pad_leading(to_string(n), 12, "0")
        File.write!(Path.join(dir, id <> ".jsonl"), String.replace(user(ctx), @id, id))
        id
      end

    assert {:ok, first, cursor} = Sources.claude_page(ctx.source, nil, [], ctx.opts)
    assert length(first) == 50 and is_binary(cursor)
    assert {:ok, second, nil} = Sources.claude_page(ctx.source, cursor, [], ctx.opts)
    assert Enum.sort(Enum.map(first ++ second, & &1.native_id)) == expected
  end

  test "a partial transcript is pending, never used to infer a private title", ctx do
    File.write!(ctx.transcript, "{\"type\":\"us")
    assert {:error, :partial} = Transcript.header(ctx.transcript)
    File.write!(ctx.transcript, user(ctx))
    assert {:ok, %{title: nil, native_id: @id} = header} = Transcript.header(ctx.transcript)
    refute inspect(header) =~ "private prompt"

    File.write!(
      ctx.transcript,
      ~s({"type":"custom-title","customTitle":"Check retries","sessionId":"#{@id}"}\n),
      [:append]
    )

    assert {:ok, %{title: "Check retries"}} = Transcript.header(ctx.transcript)
    # One transcript the computer cannot read yet leaves the page whole.
    other = String.replace(ctx.transcript, @id, "1a2b3c4d-0001-4e5f-8a9b-0c1d2e3f4a09")
    File.write!(other, "{\"type\":\"us")
    assert {:ok, [row], nil} = Sources.claude_page(ctx.source, nil, [], ctx.opts)
    assert row.holder == "idle"
    assert row.source == "cli"
    refute inspect(row) =~ "private prompt"
  end

  test "a scan whose Claude Code live list fails still lists the sessions and says why", ctx do
    File.write!(ctx.transcript, user(ctx))
    store = CodingStore.start!()

    assert {:ok, :active} =
             MachineStore.operation({:catalog, {:activate, ctx.source}}, server: store)

    stub = Path.join(Path.dirname(ctx.project), "claude")
    File.write!(stub, "#!/bin/sh\nexit 3\n")
    File.chmod!(stub, 0o700)
    File.mkdir_p!(ctx.opts[:home])

    opts =
      ctx.opts ++
        [
          worker: start_supervised!({WorkerManager, name: nil}),
          find_executable: fn "claude" -> stub end,
          user: "fixture",
          path: "/bin:/usr/bin"
        ]

    log =
      capture_log(fn ->
        assert {:ok, %{changed: 1, coverage: {:incomplete, "agent_list_unavailable"}}} =
                 Sources.scan(ctx.source, store, opts)
      end)

    assert log =~ "Claude Code"
    list = MachineStore.operation({:catalog, {:list, ctx.source, %{}}}, server: store)
    assert {:ok, %{rows: [task], coverage: [coverage]}} = list
    assert %{state: "incomplete", reason: "agent_list_unavailable"} = coverage

    # Who holds the session is unknown until Claude Code's list is read again.
    grant = {:catalog, {:grant, ctx.source, task.folder_id, task.folder_revision}}
    assert {:ok, :approved} = MachineStore.operation(grant, server: store)

    assert {:ok, %{holder: "unknown"}} =
             MachineStore.operation({:catalog, {:open, ctx.source, task.task_id}}, server: store)
  end

  # The quiet hold: a process at its prompt holds the session and works in
  # none of it, so the session takes a turn from Fermix.
  test "a live Claude process holds its open session, and only a busy one works in it", ctx do
    File.write!(ctx.transcript, user(ctx))
    entry = &[%{"sessionId" => @id, "pid" => 321, "status" => &1}]

    assert {:ok, %{holder: "external", quiet: true}} =
             Sources.claude_entry(ctx.transcript, ctx.source, entry.("idle"), ctx.opts)

    # Any other word, one Fermix does not know included, reads as working.
    for status <- ~w(busy running waiting active unknown) do
      assert {:ok, %{holder: "external", quiet: false}} =
               Sources.claude_entry(ctx.transcript, ctx.source, entry.(status), ctx.opts)
    end

    assert {:ok, %{holder: "idle", quiet: false}} =
             Sources.claude_entry(ctx.transcript, ctx.source, entry.("stopped"), ctx.opts)

    assert {:ok, %{holder: nil, quiet: nil}} =
             Sources.claude_entry(ctx.transcript, ctx.source, :passive, ctx.opts)
  end

  test "a background Claude session holds the session and works in it until it finishes", ctx do
    File.write!(ctx.transcript, user(ctx))
    entry = &[%{"sessionId" => @id, "kind" => "background", "status" => "idle", "state" => &1}]

    assert {:ok, %{holder: "external", quiet: false}} =
             Sources.claude_entry(ctx.transcript, ctx.source, entry.("blocked"), ctx.opts)

    for state <- ~w(completed failed stopped) do
      assert {:ok, %{holder: "idle", quiet: false}} =
               Sources.claude_entry(ctx.transcript, ctx.source, entry.(state), ctx.opts)
    end
  end

  test "a Claude header captures the latest real prompt ID, never a tool result, sidechain or prompt text",
       ctx do
    user = Jason.decode!(user(ctx))

    rows = [
      Map.put(user, "uuid", "first"),
      Map.put(user, "uuid", "second"),
      Map.merge(user, %{
        "uuid" => "tool",
        "message" => %{"content" => [%{"type" => "tool_result"}]}
      }),
      Map.merge(user, %{"uuid" => "fork", "isSidechain" => true})
    ]

    File.write!(ctx.transcript, Enum.map(rows, &[Jason.encode!(&1), "\n"]))
    assert {:ok, %{native_turn: "second"} = header} = Transcript.header(ctx.transcript)
    refute inspect(header) =~ "private prompt"
  end

  test "only native file identity is trusted and title reads stay bounded", ctx do
    File.write!(ctx.transcript, user(ctx) <> String.duplicate("x", 2_000_000) <> "\n")
    assert {:ok, %{native_id: @id, read_bytes: n}} = Transcript.header(ctx.transcript)
    assert n <= 131_072
    File.write!(ctx.transcript, String.replace(user(ctx), @id, "different"))
    assert {:error, :session_mismatch} = Transcript.header(ctx.transcript)
    link = ctx.transcript <> ".link"
    File.ln_s!(ctx.transcript, link)
    assert {:error, _} = Transcript.header(link)
  end

  test "Codex covers every source kind, both archive states and never copies preview text", ctx do
    source = %{ctx.source | vendor: "codex"}
    params = Sources.codex_params(nil)
    assert params["limit"] == 50
    assert params["currentAccountOnly"]

    assert params["sourceKinds"] ==
             ~w(cli vscode exec appServer subAgent subAgentReview subAgentCompact subAgentThreadSpawn subAgentOther unknown)

    refute params["archived"]

    data = [
      %{
        "id" => @id,
        "preview" => "private task",
        "cwd" => ctx.project,
        "source" => "vscode",
        "status" => %{"type" => "active"},
        "updatedAt" => 1
      }
    ]

    assert {:ok, [row], next} =
             Sources.codex_page(source, params, %{"data" => data, "nextCursor" => nil}, ctx.opts)

    assert row.holder == "external"
    assert row.source == "vscode"
    refute inspect(row) =~ "private task"
    archived = Sources.codex_params(next)
    assert archived["archived"]

    assert {:ok, [%{archived: true}], nil} =
             Sources.codex_page(source, archived, %{"data" => data}, ctx.opts)
  end

  test "Codex names no hold another app-server cannot see, so only its resume arbitrates", ctx do
    source = %{ctx.source | vendor: "codex"}
    params = Sources.codex_params(nil)
    base = %{"cwd" => ctx.project, "updatedAt" => 1}

    data =
      for {id, status} <- [a: "notLoaded", b: "idle", c: "active", d: "systemError"],
          do: Map.merge(base, %{"id" => "#{id}", "status" => %{"type" => status}})

    assert {:ok, rows, _} = Sources.codex_page(source, params, %{"data" => data}, ctx.opts)
    assert Enum.map(rows, & &1.holder) == ~w(idle idle external unknown)
  end

  test "a Codex helper thread keeps its kind and the parent its source names", ctx do
    source = %{ctx.source | vendor: "codex"}
    params = Sources.codex_params(nil)
    base = %{"cwd" => ctx.project, "updatedAt" => 1}
    spawn = %{"thread_spawn" => %{"parent_thread_id" => "parent-1", "depth" => 1}}

    data = [
      Map.merge(base, %{"id" => "a", "source" => %{"subAgent" => %{"other" => "guardian"}}}),
      Map.merge(base, %{"id" => "b", "source" => %{"subAgent" => spawn}}),
      Map.merge(base, %{"id" => "c", "source" => %{"subAgent" => "review"}}),
      Map.merge(base, %{"id" => "d", "source" => %{"custom" => "atlas"}})
    ]

    assert {:ok, [guardian, spawned, review, custom], _} =
             Sources.codex_page(source, params, %{"data" => data}, ctx.opts)

    assert %{source: "subAgentOther", parent_id: nil} = guardian
    assert %{source: "subAgentThreadSpawn", parent_id: "parent-1"} = spawned
    assert %{source: "subAgentReview", parent_id: nil} = review
    assert %{source: "unknown", parent_id: nil} = custom
  end

  test "a corrupt Codex row does not bury good sessions or lose their repair stamps", ctx do
    source = %{ctx.source | vendor: "codex"}
    file = Path.join(source.dir, "sessions/2026/01/04/rollout-#{@id}.jsonl")
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "{}\n")
    row = %{"id" => @id, "cwd" => ctx.project, "updatedAt" => 2, "path" => file}
    params = Sources.codex_params(nil)

    assert {:ok, [%{stamp: mark, source_path: ^file}], %{"archived" => true}} =
             Sources.codex_page(source, params, %{"data" => [%{}, row]}, ctx.opts)

    assert is_binary(mark)
    bad = Map.put(row, "path", Path.join(ctx.project, "outside.jsonl"))
    assert {:ok, [item], _} = Sources.codex_page(source, params, %{"data" => [bad]}, ctx.opts)
    refute Map.has_key?(item, :source_path)
  end

  test "Git worktrees share a project, never an execution root", ctx do
    extra = Path.join(Path.dirname(ctx.project), "other")
    name = Path.join(ctx.project, ".git/worktrees/other")
    File.mkdir!(extra)
    File.mkdir_p!(name)
    File.write!(Path.join(extra, ".git"), "gitdir: " <> name <> "\n")
    File.write!(Path.join(name, "commondir"), "../..\n")
    File.write!(Path.join(name, "gitdir"), Path.join(extra, ".git"))
    assert {:ok, a} = Folders.folder(ctx.project, ctx.source, ctx.opts)
    assert {:ok, b} = Folders.folder(extra, ctx.source, ctx.opts)
    assert a.project_id == b.project_id
    refute a.folder_id == b.folder_id
    refute a.root == b.root
  end

  test "a folder inside a git submodule is a repository of its own", ctx do
    sub = Path.join(ctx.project, "vendor/lib")
    modules = Path.join(ctx.project, ".git/modules/lib")
    File.mkdir_p!(sub)
    File.mkdir_p!(modules)
    File.write!(Path.join(modules, "HEAD"), "ref: refs/heads/main\n")
    File.write!(Path.join(sub, ".git"), "gitdir: ../../.git/modules/lib\n")
    assert {:ok, outer} = Folders.folder(ctx.project, ctx.source, ctx.opts)
    assert {:ok, inner} = Folders.folder(sub, ctx.source, ctx.opts)
    assert inner.root == inner.cwd and String.ends_with?(inner.cwd, "/vendor/lib")
    assert is_binary(inner.project_id)
    refute inner.project_id == outer.project_id
  end

  test "a session's folder reads as gone, as Code's own, or as one the computer cannot read",
       ctx do
    entry = fn cwd ->
      File.write!(ctx.transcript, String.replace(user(ctx), ctx.project, cwd))
      assert {:ok, row} = Sources.claude_entry(ctx.transcript, ctx.source, [], ctx.opts)
      row
    end

    gone = Path.join(ctx.project, "gone")
    assert entry.(gone).folder_id == Inventory.unavailable(gone)
    home = ctx.opts[:os_home]
    assert entry.(home).folder_id == Inventory.unavailable(home)
    damaged = Path.join(ctx.project, "damaged")
    File.mkdir_p!(damaged)
    File.write!(Path.join(damaged, ".git"), "gitdir: nowhere\n")
    assert entry.(damaged).folder_id == Inventory.unreadable(damaged)
    assert entry.(damaged).cwd == damaged
  end

  @other "1a2b3c4d-0001-4e5f-8a9b-0c1d2e3f4a02"

  test "a full scan reads again only the transcripts that changed, and every hold still follows Claude Code's list",
       ctx do
    other = String.replace(ctx.transcript, @id, @other)
    File.write!(ctx.transcript, titled(ctx, @id, "First"))
    File.write!(other, titled(ctx, @other, "Second"))
    {store, list, opts} = scanning(ctx)

    assert {{:ok, %{changed: 2}}, read} =
             headers_read(fn -> Sources.scan(ctx.source, store, opts) end)

    assert Enum.sort(read) == Enum.sort([ctx.transcript, other])
    assert %{"First" => %{holder: "idle"}, "Second" => %{holder: "idle"}} = rows(store, ctx)

    # The second session grows and another app opens the first.
    File.write!(other, custom_title(@other, "Second, renamed"), [:append])
    File.write!(list, Jason.encode!([%{"sessionId" => @id, "pid" => 321, "status" => "busy"}]))

    # The list is read after the first scan's observations ended.
    opts = Keyword.put(opts, :clock, fn -> 4_102_444_800 end)

    assert {{:ok, %{changed: 2}}, [^other]} =
             headers_read(fn -> Sources.scan(ctx.source, store, opts) end)

    assert %{"First" => %{holder: "external"}, "Second, renamed" => %{holder: "idle"}} =
             rows(store, ctx)
  end

  test "a session whose folder could not be found is looked at again by each full scan until it is",
       ctx do
    later = Path.join(Path.dirname(ctx.project), "later")
    File.write!(ctx.transcript, String.replace(titled(ctx, @id, "Later"), ctx.project, later))
    {store, _list, opts} = scanning(ctx)

    assert {:ok, %{changed: 1}} = Sources.scan(ctx.source, store, opts)
    assert %{"Later" => %{folder_id: gone}} = rows(store, ctx)
    assert gone == Inventory.unavailable(later)

    # The folder appears; its transcript is as it was.
    File.mkdir_p!(later)

    assert {{:ok, %{changed: 1}}, [_]} =
             headers_read(fn -> Sources.scan(ctx.source, store, opts) end)

    assert %{"Later" => %{folder_id: found}} = rows(store, ctx)
    refute found == gone
  end

  defp titled(ctx, id, title),
    do: String.replace(user(ctx), @id, id) <> custom_title(id, title)

  defp custom_title(id, title),
    do: Jason.encode!(%{type: "custom-title", customTitle: title, sessionId: id}) <> "\n"

  # An active store and a Claude Code stub whose list of running sessions
  # is the file the test writes.
  defp scanning(ctx) do
    store = CodingStore.start!()

    assert {:ok, :active} =
             MachineStore.operation({:catalog, {:activate, ctx.source}}, server: store)

    list = Path.join(Path.dirname(ctx.project), "agents.json")
    File.write!(list, "[]")
    stub = Path.join(Path.dirname(ctx.project), "claude")
    File.write!(stub, "#!/bin/sh\ncat '#{list}'\n")
    File.chmod!(stub, 0o700)
    File.mkdir_p!(ctx.opts[:home])

    opts =
      ctx.opts ++
        [
          worker: start_supervised!({WorkerManager, name: nil}),
          find_executable: fn "claude" -> stub end,
          user: "fixture",
          path: "/bin:/usr/bin"
        ]

    {store, list, opts}
  end

  defp rows(store, ctx) do
    assert {:ok, %{rows: rows}} =
             MachineStore.operation({:catalog, {:list, ctx.source, %{}}}, server: store)

    Map.new(rows, &{&1.title, &1})
  end

  # The transcripts a scan reads the header of. A process does not see its
  # own calls traced, so a process of the test's own scans.
  defp headers_read(scan) do
    test = self()

    reader =
      spawn_link(fn ->
        receive do
          :scan -> send(test, {:scanned, scan.()})
        end
      end)

    session = :trace.session_create(:sources_headers_read, self(), [])
    on_exit(fn -> :trace.session_destroy(session) end)
    Code.ensure_loaded!(Transcript)
    assert :trace.function(session, {Transcript, :header, 1}, true, [:local]) == 1
    assert :trace.process(session, reader, true, [:call]) == 1
    send(reader, :scan)
    assert_receive {:scanned, result}, 10_000
    ref = :trace.delivered(session, :all)
    assert_receive {:trace_delivered, :all, ^ref}, 10_000
    :trace.session_destroy(session)
    {result, headers([])}
  end

  defp headers(acc) do
    receive do
      {:trace, _, :call, {Transcript, :header, [path]}} -> headers([path | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
