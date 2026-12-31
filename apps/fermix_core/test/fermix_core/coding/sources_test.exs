defmodule FermixCore.Coding.SourcesTest do
  use ExUnit.Case, async: true
  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Executor.ClaudeSource
  alias FermixCore.Coding.Executor.ClaudeTranscript
  alias FermixCore.Coding.Executor.CodexSource
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Sources
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Store.Inventory
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm
  import ExUnit.CaptureLog

  @id "1a2b3c4d-0001-4e5f-8a9b-0c1d2e3f4a01"

  # One worker for the file, as an engine has one.
  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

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

    assert {:ok, first, cursor} = ClaudeSource.page(ctx.source, nil, [], ctx.opts)
    assert length(first) == 50 and is_binary(cursor)
    assert {:ok, second, nil} = ClaudeSource.page(ctx.source, cursor, [], ctx.opts)
    assert Enum.sort(Enum.map(first ++ second, & &1.native_id)) == expected
  end

  test "a partial transcript is pending, and one with no title offers its first prompt's", ctx do
    File.write!(ctx.transcript, "{\"type\":\"us")
    assert {:error, :partial} = ClaudeTranscript.header(ctx.transcript)
    File.write!(ctx.transcript, user(ctx))
    assert {:ok, %{title: nil, native_id: @id} = header} = ClaudeTranscript.header(ctx.transcript)
    assert header.prompt_title == "entire private prompt"

    File.write!(
      ctx.transcript,
      ~s({"type":"custom-title","customTitle":"Check retries","sessionId":"#{@id}"}\n),
      [:append]
    )

    assert {:ok, %{title: "Check retries"} = named} = ClaudeTranscript.header(ctx.transcript)
    refute inspect(named) =~ "private prompt"
    # One transcript the computer cannot read yet leaves the page whole.
    other = String.replace(ctx.transcript, @id, "1a2b3c4d-0001-4e5f-8a9b-0c1d2e3f4a09")
    File.write!(other, "{\"type\":\"us")
    assert {:ok, [row], nil} = ClaudeSource.page(ctx.source, nil, [], ctx.opts)
    assert row.holder == "idle"
    assert row.source == "cli"
    refute inspect(row) =~ "private prompt"
  end

  # A picture in the first prompt can be longer than the windows, and the
  # last window then names the folder a command's `cd` moved to.
  test "a session that opened with a picture is in the folder it opened in, wherever it moved",
       ctx do
    row = &(Jason.encode!(Map.merge(%{sessionId: @id, cwd: ctx.project}, &1)) <> "\n")
    picture = %{type: "image", source: %{data: String.duplicate("A", 300_000)}}
    opened = row.(%{type: "user", message: %{content: [picture, %{type: "text", text: "Go"}]}})
    reply = &row.(%{type: "assistant", cwd: &1, message: %{content: &2}})
    moved = Path.join(ctx.project, "web")
    queued = Jason.encode!(%{type: "queue-operation", sessionId: @id}) <> "\n"
    later = List.duplicate(reply.(moved, String.duplicate("b", 1_000)), 100)

    File.write!(ctx.transcript, [queued, opened, reply.(ctx.project, "On it"), later])
    assert {:ok, %{cwd: cwd, read_bytes: n}} = ClaudeTranscript.header(ctx.transcript)
    assert cwd == ctx.project
    assert n < File.stat!(ctx.transcript).size + 131_072

    # Nothing after the picture says where the session opened yet.
    File.write!(ctx.transcript, [queued, opened])
    assert {:error, :partial} = ClaudeTranscript.header(ctx.transcript)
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
          worker: ctx.worker,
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
  # none of it.
  test "a live Claude process holds its open session, and only a busy one works in it", ctx do
    File.write!(ctx.transcript, user(ctx))
    entry = &[%{"sessionId" => @id, "pid" => 321, "status" => &1}]

    assert {:ok, %{holder: "external", quiet: true}} =
             ClaudeSource.entry(ctx.transcript, ctx.source, entry.("idle"), ctx.opts)

    # Any other word, one Fermix does not know included, reads as working.
    for status <- ~w(busy running waiting active unknown) do
      assert {:ok, %{holder: "external", quiet: false}} =
               ClaudeSource.entry(ctx.transcript, ctx.source, entry.(status), ctx.opts)
    end

    assert {:ok, %{holder: "idle", quiet: false}} =
             ClaudeSource.entry(ctx.transcript, ctx.source, entry.("stopped"), ctx.opts)

    assert {:ok, %{holder: nil, quiet: nil}} =
             ClaudeSource.entry(ctx.transcript, ctx.source, :passive, ctx.opts)
  end

  test "a background Claude session holds the session and works in it until it finishes", ctx do
    File.write!(ctx.transcript, user(ctx))
    entry = &[%{"sessionId" => @id, "kind" => "background", "status" => "idle", "state" => &1}]

    assert {:ok, %{holder: "external", quiet: false}} =
             ClaudeSource.entry(ctx.transcript, ctx.source, entry.("blocked"), ctx.opts)

    for state <- ~w(completed failed stopped) do
      assert {:ok, %{holder: "idle", quiet: false}} =
               ClaudeSource.entry(ctx.transcript, ctx.source, entry.(state), ctx.opts)
    end
  end

  # A transcript of `rows`, each a row of this session in the checkout.
  defp written(ctx, rows) do
    base = %{"sessionId" => @id, "cwd" => ctx.project}
    File.write!(ctx.transcript, Enum.map(rows, &[Jason.encode!(Map.merge(base, &1)), "\n"]))
    assert {:ok, header} = ClaudeTranscript.header(ctx.transcript)
    header
  end

  defp said(content, fields \\ %{}),
    do: Map.merge(%{"type" => "user", "message" => %{"content" => content}}, fields)

  defp asks(turn), do: said("Count the crates", %{"uuid" => turn})

  defp answer(model),
    do: %{"type" => "assistant", "message" => %{"model" => model, "content" => "Twelve"}}

  # A step's result that alone is more than a header reads of the end.
  defp crowded,
    do: said([%{"type" => "tool_result", "content" => String.duplicate("a", 140_000)}])

  test "a Claude title is the owner's or the agent's before it is a prompt's, and says whose",
       ctx do
    made = %{"type" => "ai-title", "aiTitle" => "Retry fix"}
    named = %{"type" => "custom-title", "customTitle" => "Orchard"}
    prompt = said("Fix the retries")

    assert %{title: nil, prompt_title: "Fix the retries", generated: false} =
             written(ctx, [prompt])

    header = written(ctx, [prompt, made])
    assert %{title: "Retry fix", prompt_title: nil, generated: true} = header
    header = written(ctx, [prompt, named, made])
    assert %{title: "Orchard", prompt_title: nil, generated: false} = header
    # A name taken away again is none.
    header = written(ctx, [prompt, named, %{named | "customTitle" => " "}])
    assert %{title: nil, prompt_title: "Fix the retries", generated: false} = header
  end

  test "the first prompt is the first thing the owner said, never what Claude Code wrote around it",
       ctx do
    image = %{"type" => "image", "source" => %{"type" => "base64", "data" => "aW1n"}}
    text = &%{"type" => "text", "text" => &1}

    around = [
      said("Injected context", %{"isMeta" => true}),
      said("A helper's instruction", %{"isSidechain" => true}),
      said("A summary of what came before", %{"isCompactSummary" => true}),
      said("A helper finished", %{"origin" => %{"kind" => "task-notification"}}),
      said([%{"type" => "tool_result", "content" => "Output"}]),
      said("[Request interrupted by user]"),
      said([text.("[Request interrupted by user for tool use]")]),
      said(
        "<command-name>/model</command-name>\n  <command-message>model</command-message>\n" <>
          "  <command-args></command-args>"
      ),
      said("<local-command-stdout>Set the model\nto another</local-command-stdout>"),
      said("<bash-input>ls</bash-input>"),
      said("<bash-stdout>notes.txt</bash-stdout><bash-stderr></bash-stderr>"),
      said([text.("<ide_opened_file>notes.txt is open</ide_opened_file>")]),
      said([image])
    ]

    assert %{title: nil, prompt_title: nil} = written(ctx, around)

    for {content, title} <- [
          {"\n\nFix the retries\nand the tests", "Fix the retries"},
          {[image, text.("Fix the retries")], "Fix the retries"},
          {[text.("<ide_selection>a line</ide_selection>"), text.("Fix this line")],
           "Fix this line"},
          {"<system-reminder>\nA note\n</system-reminder>\nFix the retries", "Fix the retries"},
          {"<b>bold</b> shows as text", "<b>bold</b> shows as text"},
          {"<command-name> is not closed", "<command-name> is not closed"}
        ] do
      rows = around ++ [said(content), said("A later prompt")]
      assert %{title: nil, prompt_title: ^title} = written(ctx, rows)
    end
  end

  test "a first prompt's title shows no secret, in a Claude transcript or a Codex list", ctx do
    prompt = "export GITHUB_TOKEN=ghp_#{String.duplicate("Zq7", 12)} then deploy"
    title = "export [REDACTED:env] then deploy"
    assert %{prompt_title: ^title} = written(ctx, [said(prompt)])

    source = %{ctx.source | vendor: "codex"}
    row = %{"id" => "a", "cwd" => ctx.project, "updatedAt" => 1, "preview" => prompt}

    assert {:ok, [%{prompt_title: ^title}], _} =
             CodexSource.page(source, CodexSource.params(nil), %{"data" => [row]}, ctx.opts)
  end

  test "a later prompt is never taken for a first one the header's opening does not hold", ctx do
    long = said(String.duplicate("a", 140_000))
    assert %{title: nil, prompt_title: nil} = written(ctx, [long, said("A later prompt")])
    # The opening alone holds it, however long the session grew.
    grown = [said("Fix the retries"), long, said("A later prompt")]
    assert %{title: nil, prompt_title: "Fix the retries"} = written(ctx, grown)
  end

  test "a Claude header captures the latest real prompt ID, never a tool result or a sidechain",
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
    assert {:ok, %{native_turn: "second"}} = ClaudeTranscript.header(ctx.transcript)

    # A command is a turn once Claude answers it.
    command = %{"message" => %{"content" => "<command-name>/shelf</command-name>"}}
    command = user |> Map.put("uuid", "command") |> Map.merge(command)
    File.write!(ctx.transcript, [Jason.encode!(command), "\n"], [:append])
    assert {:ok, %{native_turn: "second"}} = ClaudeTranscript.header(ctx.transcript)
    answer = Map.merge(user, %{"type" => "assistant", "uuid" => "answer"})
    File.write!(ctx.transcript, [Jason.encode!(answer), "\n"], [:append])
    assert {:ok, %{native_turn: "command"}} = ClaudeTranscript.header(ctx.transcript)
  end

  # Claude Code writes undated records, and touches the file, when a session
  # is only opened or closed.
  test "a Claude session's time is its newest dated record's, or the file's where the end dates none",
       ctx do
    user = Jason.decode!(user(ctx))
    dated = Map.put(user, "timestamp", "2026-03-04T05:06:07.890Z")
    {:ok, worked, _} = DateTime.from_iso8601("2026-03-04T05:06:07Z")
    worked = DateTime.to_unix(worked)
    undated = [%{"type" => "last-prompt"}, %{"type" => "cost-state", "timestamp" => nil}]

    header = fn rows, at ->
      File.write!(ctx.transcript, Enum.map(rows, &[Jason.encode!(&1), "\n"]))
      File.touch!(ctx.transcript, at)
      assert {:ok, row} = ClaudeTranscript.header(ctx.transcript)
      {row.updated_at, row.written_at}
    end

    later = worked + 7_200
    assert header.([dated], later) == {worked, later}
    assert header.([dated | undated], later) == {worked, later}
    assert header.([user | undated], later) == {later, later}
    assert header.([%{dated | "timestamp" => "yesterday"}], later) == {later, later}
    # A record dated past the file's own time says nothing better.
    assert header.([dated], worked - 60) == {worked - 60, worked - 60}
  end

  # What Claude Code writes on its own into a quiet session, its recap for an
  # owner who is away among it, and a command nobody answers are no work.
  test "a Claude session's time is the last record a turn wrote, not one written beside it",
       ctx do
    row = fn attrs, second ->
      ctx
      |> user()
      |> Jason.decode!()
      |> Map.merge(attrs)
      |> Map.put("timestamp", "2026-03-04T05:06:#{second}Z")
    end

    says = fn text -> %{"message" => %{"content" => text}} end
    turn = row.(%{}, "10")
    {:ok, from, _} = DateTime.from_iso8601("2026-03-04T05:06:00Z")
    at = DateTime.to_unix(from)

    time = fn rows ->
      File.write!(ctx.transcript, Enum.map(rows, &[Jason.encode!(&1), "\n"]))
      File.touch!(ctx.transcript, at + 900)
      assert {:ok, %{updated_at: time}} = ClaudeTranscript.header(ctx.transcript)
      time - at
    end

    for {what, beside} <- [
          {"its own recap", %{"type" => "system", "subtype" => "away_summary"}},
          {"a boundary", %{"type" => "system", "subtype" => "compact_boundary"}},
          {"a note", %{"type" => "system", "subtype" => "informational"}},
          {"an attachment", %{"type" => "attachment"}},
          {"the summary it goes on from",
           Map.put(says.("So far, plums."), "isCompactSummary", true)},
          {"a caveat", Map.put(says.("Do not answer these."), "isMeta", true)},
          {"a command", says.("<command-name>/model</command-name>")},
          {"what it printed", says.("<local-command-stdout>Set.</local-command-stdout>")},
          {"a reply no model gave",
           %{"type" => "assistant", "message" => %{"model" => "<synthetic>", "content" => []}}}
        ] do
      assert {time.([turn, row.(beside, "40")]), what} == {10, what}
      # Where the end holds nothing a turn wrote, its newest date is the best there is.
      assert {time.([row.(beside, "40")]), what} == {40, what}
    end

    result = [%{"type" => "tool_result", "content" => "3 pears"}]
    peer = %{"kind" => "peer", "name" => "Orchard", "body" => "Pears?"}

    for {what, wrote} <- [
          {"a prompt", says.("And the plums?")},
          {"a tool's result", says.(result)},
          {"another session's message",
           says.("Pears?") |> Map.merge(%{"isMeta" => true, "origin" => peer})},
          {"a stop", says.([%{"type" => "text", "text" => "[Request interrupted by user]"}])},
          {"a helper's report",
           Map.put(says.("Done."), "origin", %{"kind" => "task-notification"})},
          {"a helper's own record", Map.put(says.(result), "isSidechain", true)},
          {"a reply", %{"type" => "assistant", "message" => %{"model" => "claude-pear"}}},
          {"an error of the API's",
           %{
             "type" => "assistant",
             "isApiErrorMessage" => true,
             "message" => %{"model" => "<synthetic>"}
           }}
        ] do
      assert {time.([turn, row.(wrote, "40")]), what} == {40, what}
    end
  end

  # A turn that wrote more than the last window hides its own prompt there.
  test "a Claude header names no turn when what it reads of the end holds no prompt", ctx do
    user = Jason.decode!(user(ctx))
    result = %{"type" => "tool_result", "content" => String.duplicate("a", 140_000)}
    reply = Map.merge(user, %{"uuid" => "tool", "message" => %{"content" => [result]}})
    title = %{"type" => "ai-title", "aiTitle" => "Apples", "sessionId" => @id}
    prompts = [Map.put(user, "uuid", "first"), Map.put(user, "uuid", "second")]
    write = &File.write!(ctx.transcript, Enum.map(&1, fn row -> [Jason.encode!(row), "\n"] end))

    write.(prompts ++ [reply, title])
    assert {:ok, %{native_turn: nil, title: "Apples"}} = ClaudeTranscript.header(ctx.transcript)
    # The end is inside one record.
    write.(prompts ++ [reply])
    assert {:ok, %{native_turn: nil}} = ClaudeTranscript.header(ctx.transcript)
    write.(prompts ++ [reply, Map.put(user, "uuid", "third")])
    assert {:ok, %{native_turn: "third"}} = ClaudeTranscript.header(ctx.transcript)
  end

  test "a Claude header names the model that answered the newest turn, none until one has", ctx do
    first = [asks("first"), answer("meadow-4-9")]
    refused = answer("<synthetic>")
    models = &Map.take(written(ctx, &1), [:model, :turn_model])

    assert models.(first) == %{model: "meadow-4-9", turn_model: "meadow-4-9"}

    # The session's is the last one it ran, whatever its newest turn waits for.
    for rows <- [[asks("second")], [asks("second"), refused]] do
      assert models.(first ++ rows) == %{model: "meadow-4-9", turn_model: nil}
    end

    rows = first ++ [asks("second"), answer("meadow-5-2")]
    assert models.(rows) == %{model: "meadow-5-2", turn_model: "meadow-5-2"}

    # The newest turn's prompt is before what is read of the end.
    title = %{"type" => "ai-title", "aiTitle" => "Crates"}
    rows = [asks("first"), crowded(), answer("meadow-4-9"), title]
    assert models.(rows) == %{model: "meadow-4-9", turn_model: "meadow-4-9"}
  end

  # The opening is read for the folder and the first prompt; its dates are the
  # session's oldest.
  test "a Claude header takes no time from the opening when what it reads of the end holds none",
       ctx do
    user = Map.put(Jason.decode!(user(ctx)), "timestamp", "2026-03-04T05:06:07.890Z")
    result = %{"type" => "tool_result", "content" => String.duplicate("a", 140_000)}
    reply = Map.merge(user, %{"uuid" => "tool", "message" => %{"content" => [result]}})
    title = %{"type" => "ai-title", "aiTitle" => "Apples", "sessionId" => @id}

    for rows <- [[user, reply], [user, reply, title]] do
      File.write!(ctx.transcript, Enum.map(rows, &[Jason.encode!(&1), "\n"]))
      assert {:ok, %{updated_at: at, written_at: at}} = ClaudeTranscript.header(ctx.transcript)
    end

    File.write!(ctx.transcript, Enum.map([user, reply, user], &[Jason.encode!(&1), "\n"]))
    assert {:ok, %{updated_at: 1_772_600_767}} = ClaudeTranscript.header(ctx.transcript)
  end

  test "only native file identity is trusted and title reads stay bounded", ctx do
    File.write!(ctx.transcript, user(ctx) <> String.duplicate("x", 2_000_000) <> "\n")
    assert {:ok, %{native_id: @id, read_bytes: n}} = ClaudeTranscript.header(ctx.transcript)
    assert n <= 131_072
    File.write!(ctx.transcript, String.replace(user(ctx), @id, "different"))
    assert {:error, :session_mismatch} = ClaudeTranscript.header(ctx.transcript)
    link = ctx.transcript <> ".link"
    File.ln_s!(ctx.transcript, link)
    assert {:error, _} = ClaudeTranscript.header(link)
  end

  test "Codex covers every source kind and both archive states", ctx do
    source = %{ctx.source | vendor: "codex"}
    params = CodexSource.params(nil)
    assert params["limit"] == 50
    assert params["currentAccountOnly"]

    assert params["sourceKinds"] ==
             ~w(cli vscode exec appServer subAgent subAgentReview subAgentCompact subAgentThreadSpawn subAgentOther unknown)

    refute params["archived"]

    data = [
      %{
        "id" => @id,
        "cwd" => ctx.project,
        "source" => "vscode",
        "status" => %{"type" => "active"},
        "updatedAt" => 1
      }
    ]

    assert {:ok, [row], next} =
             CodexSource.page(source, params, %{"data" => data, "nextCursor" => nil}, ctx.opts)

    assert row.holder == "external"
    assert row.source == "vscode"
    archived = CodexSource.params(next)
    assert archived["archived"]

    assert {:ok, [%{archived: true}], nil} =
             CodexSource.page(source, archived, %{"data" => data}, ctx.opts)
  end

  test "a Codex thread with no name offers its first message's, the preview Codex lists", ctx do
    source = %{ctx.source | vendor: "codex"}
    base = %{"cwd" => ctx.project, "updatedAt" => 1}
    preview = "\n  Fix the retries \nand the tests"

    data = [
      Map.merge(base, %{"id" => "a", "name" => nil, "preview" => preview}),
      Map.merge(base, %{"id" => "b", "name" => "Retry fix", "preview" => preview}),
      Map.merge(base, %{"id" => "c", "preview" => ""}),
      Map.merge(base, %{"id" => "d", "preview" => nil})
    ]

    assert {:ok, rows, _} =
             CodexSource.page(source, CodexSource.params(nil), %{"data" => data}, ctx.opts)

    assert Enum.map(rows, &{&1.native_id, &1.title, &1.prompt_title}) == [
             {"a", nil, "Fix the retries"},
             {"b", "Retry fix", nil},
             {"c", nil, nil},
             {"d", nil, nil}
           ]
  end

  test "Codex names no hold another app-server cannot see, so only its resume arbitrates", ctx do
    source = %{ctx.source | vendor: "codex"}
    params = CodexSource.params(nil)
    base = %{"cwd" => ctx.project, "updatedAt" => 1}

    data =
      for {id, status} <- [a: "notLoaded", b: "idle", c: "active", d: "systemError"],
          do: Map.merge(base, %{"id" => "#{id}", "status" => %{"type" => status}})

    assert {:ok, rows, _} = CodexSource.page(source, params, %{"data" => data}, ctx.opts)
    assert Enum.map(rows, & &1.holder) == ~w(idle idle external unknown)
  end

  test "a Codex helper thread keeps its kind and the parent its source names", ctx do
    source = %{ctx.source | vendor: "codex"}
    params = CodexSource.params(nil)
    base = %{"cwd" => ctx.project, "updatedAt" => 1}
    spawn = %{"thread_spawn" => %{"parent_thread_id" => "parent-1", "depth" => 1}}

    data = [
      Map.merge(base, %{"id" => "a", "source" => %{"subAgent" => %{"other" => "guardian"}}}),
      Map.merge(base, %{"id" => "b", "source" => %{"subAgent" => spawn}}),
      Map.merge(base, %{"id" => "c", "source" => %{"subAgent" => "review"}}),
      Map.merge(base, %{"id" => "d", "source" => %{"custom" => "atlas"}})
    ]

    assert {:ok, [guardian, spawned, review, custom], _} =
             CodexSource.page(source, params, %{"data" => data}, ctx.opts)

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
    params = CodexSource.params(nil)

    assert {:ok, [%{stamp: mark, source_path: ^file}], %{"archived" => true}} =
             CodexSource.page(source, params, %{"data" => [%{}, row]}, ctx.opts)

    assert is_binary(mark)
    bad = Map.put(row, "path", Path.join(ctx.project, "outside.jsonl"))
    assert {:ok, [item], _} = CodexSource.page(source, params, %{"data" => [bad]}, ctx.opts)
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

  # Claude Code keeps a worktree's personal project settings in the main
  # checkout.
  test "a linked worktree names its main checkout, and no other folder has one", ctx do
    {:ok, main} = PathPolicy.resolve_links(ctx.project)
    extra = Path.join(Path.dirname(main), "other")
    name = Path.join(main, ".git/worktrees/other")
    File.mkdir_p!(Path.join(extra, "inner"))
    File.mkdir_p!(name)
    File.write!(Path.join(extra, ".git"), "gitdir: " <> name <> "\n")
    File.write!(Path.join(name, "commondir"), "../..\n")
    File.write!(Path.join(name, "gitdir"), Path.join(extra, ".git"))
    assert Folders.main_checkout(extra) == main

    sub = Path.join(main, "vendor/lib")
    modules = Path.join(main, ".git/modules/lib")
    for dir <- [sub, modules], do: File.mkdir_p!(dir)
    File.write!(Path.join(modules, "HEAD"), "ref: refs/heads/main\n")
    File.write!(Path.join(sub, ".git"), "gitdir: ../../.git/modules/lib\n")

    for other <- [main, sub, Path.dirname(main), Path.join(main, "gone")],
        do: assert(Folders.main_checkout(other) == nil, other)
  end

  # Moved or copied by hand, its repository names another folder. Claude Code
  # (2.1.358) reads no main checkout's settings there.
  test "a worktree its repository does not point back at has no main checkout", ctx do
    {:ok, main} = PathPolicy.resolve_links(ctx.project)
    [linked, copied] = for name <- ~w(other copied), do: Path.join(Path.dirname(main), name)
    metadata = Path.join(main, ".git/worktrees/other")
    for dir <- [linked, copied, metadata], do: File.mkdir_p!(dir)
    for dir <- [linked, copied], do: File.write!(Path.join(dir, ".git"), "gitdir: #{metadata}\n")
    File.write!(Path.join(metadata, "commondir"), "../..\n")
    File.write!(Path.join(metadata, "gitdir"), Path.join(linked, ".git"))

    assert Folders.main_checkout(linked) == main
    assert Folders.main_checkout(copied) == nil
    assert {:ok, %{root: ^copied}} = Folders.folder(copied, ctx.source, ctx.opts)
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
      assert {:ok, row} = ClaudeSource.entry(ctx.transcript, ctx.source, [], ctx.opts)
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

  # The scan reads the list once and then every transcript, so a session can
  # close in between: the list still names the process Fermix closed.
  test "a full scan whose list was read before Fermix closed a session leaves its hold alone",
       ctx do
    File.write!(ctx.transcript, titled(ctx, @id, "First"))
    {store, list, opts} = scanning(ctx)
    assert {:ok, %{changed: 1}} = Sources.scan(ctx.source, store, opts)

    File.write!(ctx.transcript, custom_title(@id, "Second"), [:append])
    File.write!(list, Jason.encode!([%{"sessionId" => @id, "pid" => 321, "status" => "busy"}]))
    {:ok, conn} = Sqlite3.open(:sys.get_state(store).path, mode: :readwrite)
    :ok = Sqlite3.execute(conn, "UPDATE coding_threads SET closed_at=4102444800")
    :ok = Sqlite3.close(conn)

    read_at = &Keyword.put(opts, :clock, fn -> &1 end)
    assert {:ok, _} = Sources.scan(ctx.source, store, read_at.(4_102_444_800))
    assert %{"Second" => %{holder: "idle"}} = rows(store, ctx)
    assert {:ok, %{changed: 1}} = Sources.scan(ctx.source, store, read_at.(4_102_444_801))
    assert %{"Second" => %{holder: "external"}} = rows(store, ctx)
  end

  # A terminal that closes during the scan has the list read by `Shown`, which
  # is done before the scan, knows nothing of what the scan just found, and has
  # no reason to read again.
  test "a full scan that another read of the list overtook reads it once more", ctx do
    File.write!(ctx.transcript, titled(ctx, @id, "First"))
    {store, list, opts} = scanning(ctx)
    File.write!(list, Jason.encode!([%{"sessionId" => @id, "pid" => 321, "status" => "idle"}]))
    now = System.os_time(:second)
    test = self()

    # The scan's own read of the clock is the last thing before its list; the
    # newer list is taken in as it goes on.
    clock = fn ->
      send(test, :read)
      if Process.put(:overtaken, true), do: now, else: now - 60
    end

    current = fn ->
      File.write!(list, "[]")
      newer = {:holders, ctx.source, %{}, now - 30}
      assert {:ok, _} = MachineStore.operation({:catalog, newer}, server: store)
      true
    end

    opts = Keyword.merge(opts, clock: clock, profile_current?: current)
    assert {:ok, _} = Sources.scan(ctx.source, store, opts)
    assert_received :read
    assert_received :read
    refute_received :read
    assert %{"First" => %{holder: "idle"}} = rows(store, ctx)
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

  test "a session listed under a stand-in is read again by each full scan until it has a title",
       ctx do
    File.write!(ctx.transcript, titled(ctx, @id, nil))
    {store, _list, opts} = scanning(ctx)
    # As a look that read no prompt left it: its title a stand-in, its mark
    # the transcript's own.
    {:ok, row} = ClaudeSource.entry(ctx.transcript, ctx.source, [], ctx.opts)
    page = {:page, ctx.source, [%{row | prompt_title: nil}], nil, :complete}
    assert {:ok, 1} = MachineStore.operation({:catalog, page}, server: store)
    assert %{"Claude Code session" => _} = rows(store, ctx)

    assert {{:ok, %{changed: 1}}, [_]} =
             headers_read(fn -> Sources.scan(ctx.source, store, opts) end)

    assert %{"entire private prompt" => _} = rows(store, ctx)

    assert {{:ok, %{changed: 0}}, []} =
             headers_read(fn -> Sources.scan(ctx.source, store, opts) end)
  end

  # A look can come between a turn's prompt and its first reply, when the last
  # model the transcript names is the turn before's.
  test "a terminal's turn takes the model that answers it, never the turn before's", ctx do
    turn_after(ctx, [asks("one"), answer("meadow-4-9")])
  end

  test "a terminal's turn takes no model from one a look saw only the end of", ctx do
    turn_after(ctx, [asks("one"), crowded(), answer("meadow-4-9")])
  end

  # The next turn of a session first looked at with `rows`, which "meadow-4-9" ended.
  defp turn_after(ctx, rows) do
    {store, _list, opts} = scanning(ctx)
    title = %{"type" => "custom-title", "customTitle" => "Crates"}

    look = fn rows ->
      written(ctx, [title | rows])
      assert {:ok, _} = Sources.scan(ctx.source, store, opts)
      assert %{"Crates" => row} = rows(store, ctx)
      {row.effective_model, row.model_state, row.revision}
    end

    assert {"meadow-4-9", "confirmed", _} = look.(rows)
    rows = rows ++ [asks("two")]
    assert {"meadow-4-9", "unknown", asked} = look.(rows)
    rows = rows ++ [answer("meadow-5-2")]
    assert {"meadow-5-2", "confirmed", answered} = look.(rows)
    assert answered > asked
    # What it goes on to write says nothing new of its model.
    assert {"meadow-5-2", "confirmed", ^answered} = look.(rows ++ [answer("meadow-5-2")])
  end

  defp titled(ctx, id, nil), do: String.replace(user(ctx), @id, id)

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
          worker: ctx.worker,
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
    Code.ensure_loaded!(ClaudeTranscript)
    assert :trace.function(session, {ClaudeTranscript, :header, 1}, true, [:local]) == 1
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
      {:trace, _, :call, {ClaudeTranscript, :header, [path]}} -> headers([path | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
