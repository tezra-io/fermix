defmodule FermixCore.Coding.ClaudeHostTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Executor.ClaudeHost
  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harness.Claude
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.ClaudeRequests
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  @host %{binary: "/bin/sh", models: [], auto: false, default_model: nil, config: %{}}
  @models Path.expand("../../fixtures/harness/claude_2_1_353_initialize_models.json", __DIR__)
  @selected %{model: "chosen", effort: nil, permissions: %{"mode" => "manual"}}

  # One worker for the file, as an engine has one.
  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  defp plan(task) do
    opts = [home: "/nonexistent-home", path: "/bin:/usr/bin", user: "fixture"]
    assert {:ok, %{argv: argv, session_id: id}} = ClaudeHost.plan(task, @host, @selected, opts)
    {Enum.drop_while(argv, &(&1 != "--resume" and &1 != "--session-id")), id}
  end

  test "a fork resumes the source into a session of its own ID, and a resume keeps the source's" do
    {argv, id} = plan(%{native_id: nil, fork_of: "source-id", cwd: "/work"})
    refute id == "source-id"
    assert ["--resume", "source-id", "--fork-session", "--session-id", ^id | _] = argv

    {argv, id} = plan(%{native_id: "source-id", cwd: "/work"})
    assert id == "source-id"
    assert ["--resume", "source-id" | rest] = argv
    refute "--fork-session" in rest or "--session-id" in rest

    {argv, id} = plan(%{native_id: nil, cwd: "/work"})
    assert ["--session-id", ^id | rest] = argv
    refute "--resume" in rest
  end

  # Whether telemetry is sent is the owner's choice, and the provider keeps what
  # it holds of a session only for the way that session ran (`ClaudeFlags`).
  test "a session whose owner keeps telemetry off is run without it, and a fork of it" do
    host = SafeRm.make_tmp_dir!("claude-host-flags")
    on_exit(fn -> SafeRm.rm_rf!(host) end)
    {:ok, host} = PathPolicy.resolve_links(host)
    id = "5a1d2c3b-4e5f-4a6b-8c9d-0e1f2a3b4c5d"
    file = Path.join([host, "projects", "work", id <> ".jsonl"])
    File.mkdir_p!(Path.dirname(file))
    opened = %{type: "user", sessionId: id, cwd: host, message: %{content: "Count"}}
    opts = [home: host, path: "/bin:/usr/bin", user: "fixture", claude_config_dir: host]
    resumed = %{native_id: id, cwd: host}
    forked = %{native_id: nil, fork_of: id, cwd: host}

    telemetry = fn task ->
      assert {:ok, %{env: env}} = ClaudeHost.plan(task, @host, @selected, opts)
      env["DISABLE_TELEMETRY"]
    end

    ClaudeRequests.append!(file, [opened])
    for task <- [resumed, forked], do: assert(telemetry.(task) == nil)

    for {flags, said} <- [off: "1", on: nil], task <- [resumed, forked] do
      ClaudeRequests.append!(file, ClaudeRequests.rows(flags))
      assert telemetry.(task) == said
    end

    ClaudeRequests.append!(file, ClaudeRequests.rows(:off))
    assert telemetry.(%{native_id: nil, cwd: host}) == nil
  end

  test "a running session takes a steer" do
    opts = [home: "/nonexistent-home", path: "/bin:/usr/bin", user: "fixture"]
    task = %{native_id: nil, cwd: "/work"}
    assert {:ok, %{steer: true}} = ClaudeHost.plan(task, @host, @selected, opts)
  end

  # Another session's message is on the stream only when Claude Code repeats
  # what it reads. The probe and a rename have no turn to show one in.
  test "a session repeats the messages it reads, whichever way it is launched" do
    for task <- [
          %{native_id: nil, cwd: "/work"},
          %{native_id: "source-id", cwd: "/work"},
          %{native_id: nil, fork_of: "source-id", cwd: "/work"}
        ] do
      opts = [home: "/nonexistent-home", path: "/bin:/usr/bin", user: "fixture"]
      assert {:ok, %{argv: argv}} = ClaudeHost.plan(task, @host, @selected, opts)
      assert Enum.count(argv, &(&1 == "--replay-user-messages")) == 1
    end
  end

  # Added to Claude Code's own instructions and the owner's, never in their
  # place (`--system-prompt`), and to a session a terminal started too.
  test "a session is told that its background commands end with its turn" do
    for task <- [%{native_id: nil, cwd: "/work"}, %{native_id: "source-id", cwd: "/work"}] do
      {argv, _} = plan(task)

      assert ["--append-system-prompt", note | _] =
               Enum.drop_while(argv, &(&1 != "--append-system-prompt"))

      assert note =~ "background"
      refute "--system-prompt" in argv
    end
  end

  # Claude Code's own menu puts its pinned older models under More models:
  # its initialize rows say so in `overflow`, true there and null or absent
  # on the rest. Only a true goes under More models.
  # Its `default` row names no model, and what it resolves to is not always
  # what Claude Code runs for it, so that row is not offered.
  test "a model row goes under More models exactly when Claude Code's own row says overflow" do
    row = fn value, label, extra ->
      Map.merge(%{"value" => value, "displayName" => label, "resolvedModel" => value}, extra)
    end

    rows = [
      row.("default", "Default (recommended)", %{"overflow" => nil}),
      row.("meadow", "Meadow", %{}),
      row.("meadow-4-9", "Meadow 4.9", %{"overflow" => true}),
      row.("meadow-4-8", "Meadow 4.8", %{"overflow" => false}),
      row.("meadow-4-7", "Meadow 4.7", %{"overflow" => "true"})
    ]

    assert Enum.map(ClaudeHost.models(rows), &{&1.model, &1.overflow}) == [
             {"meadow", false},
             {"meadow-4-9", true},
             {"meadow-4-8", false},
             {"meadow-4-7", false}
           ]
  end

  # The `models` Claude Code 2.1.353's initialize answered in a clean
  # environment: five aliases with no `overflow`, `default` among them, then
  # nine pinned ids with `overflow: true`, each its own resolved id. The
  # five-row list in
  # claude_2_1_353_interactive_refused.jsonl came from a throwaway VM whose
  # sign-in the API refused (the fixtures' README), and has only the aliases,
  # with no `overflow`.
  test "Claude Code 2.1.353's own list puts exactly its nine pinned models under More models" do
    models = @models |> File.read!() |> Jason.decode!() |> ClaudeHost.models()
    {under, top} = Enum.split_with(models, & &1.overflow)
    assert Enum.map(top, & &1.model) == ~w(opus fable sonnet haiku)

    assert Enum.map(under, & &1.label) == [
             "Fable 5.1",
             "Haiku 4.5",
             "Sonnet 5",
             "Opus 5",
             "Fable 5",
             "Opus 4.8",
             "Opus 4.7",
             "Opus 4.6",
             "Sonnet 4.6"
           ]

    assert Enum.all?(under, &(&1.model == &1.resolved))
  end

  # Claude Code lists no price for it: the note is what its own screen says.
  test "the models that Claude Code can run in fast mode say so, and say what it costs" do
    models = @models |> File.read!() |> Jason.decode!() |> ClaudeHost.models()
    {fast, other} = Enum.split_with(models, &is_map_key(&1, :fast))
    assert Enum.map(fast, & &1.model) == ~w(opus fable claude-opus-5 claude-opus-4-8)
    assert length(other) == length(models) - length(fast)
    note = "Draws from usage credits, even if your plan has usage left."
    for row <- fast, do: assert(row.fast == %{note: note})

    row = &%{"value" => "meadow", "displayName" => "Meadow", "supportsFastMode" => &1}

    for odd <- [false, nil, "true", 1],
        do: refute(is_map_key(hd(ClaudeHost.models([row.(odd)])), :fast))
  end

  test "Claude Code's live list says which sessions a process holds, and which one it works in" do
    entries = [
      %{"sessionId" => "at-prompt", "pid" => 11, "status" => "idle"},
      %{"sessionId" => "answering", "pid" => 12, "status" => "busy"},
      %{"sessionId" => "both", "pid" => 13, "status" => "idle"},
      %{"sessionId" => "both", "pid" => 14, "status" => "busy"},
      %{"sessionId" => "command-left", "pid" => 17, "status" => "shell"},
      %{"sessionId" => "asking", "pid" => 18, "status" => "waiting"},
      %{"sessionId" => "new-word", "pid" => 15, "status" => "thinking"},
      %{
        "sessionId" => "background",
        "kind" => "background",
        "status" => "idle",
        "state" => "running"
      },
      %{"sessionId" => "ended", "kind" => "background", "state" => "completed"},
      %{"sessionId" => "closed", "pid" => 16, "status" => "stopped"}
    ]

    assert ClaudeHost.live(entries) == %{
             "at-prompt" => :quiet,
             "answering" => :working,
             "both" => :working,
             "command-left" => :quiet,
             "asking" => :working,
             "new-word" => :working,
             "background" => :working
           }

    # A session at a prompt is that app's as much as one at work.
    assert ClaudeHost.held(entries) == [
             {"at-prompt", 11},
             {"answering", 12},
             {"both", 13},
             {"both", 14},
             {"command-left", 17},
             {"asking", 18},
             {"new-word", 15}
           ]
  end

  test "a process's own file says which session it has, by the name it goes by there" do
    file = &Jason.encode!(%{pid: 11, sessionId: &1, status: "busy"})
    assert Claude.live_session(file.("at-prompt")) == "at-prompt"
    # Half written, or of a process that has none.
    for said <- ["{\"pid\":11,", "{\"pid\":11}", "[]", ""],
        do: assert(Claude.live_session(said) == nil)
  end

  # Claude Code lists Fermix's own processes as it lists a terminal's: one a
  # session is kept loaded in after its turn, a rename's, a recap's copy. The
  # list names each by its number, and Fermix knows the ones it started.
  describe "a list that names Fermix's own process" do
    setup %{worker: worker} do
      home = SafeRm.make_tmp_dir!("code-claude-list")
      on_exit(fn -> SafeRm.rm_rf!(home) end)
      cli = Path.join(home, "claude")
      File.write!(cli, "#!/bin/sh\n[ \"$1\" = agents ] && cat \"$HOME/list\"\n")
      File.chmod!(cli, 0o700)

      %{
        home: home,
        cli: cli,
        opts: [worker: worker, home: home, user: "u", path: "/bin:/usr/bin"]
      }
    end

    # A CLI of Fermix's own at rest, which ends as its input does.
    defp started(ctx, mode \\ %{mode: "account"}) do
      assert {:ok, spec} = Native.setup("claude", "/bin/cat", [], ctx.opts)
      assert {:ok, stream} = WorkerManager.start(Map.merge(spec, mode), ctx.worker)
      stream
    end

    # A chat's run starts only with its place in the computer's store.
    defp lease do
      store = CodingStore.start!()

      claim = %{
        actor: "owner",
        source: :one_shot,
        roots: [],
        home: "test",
        generation: "run",
        holder: "run",
        request_id: "run",
        action: "run",
        expected_rev: 0,
        digest: "run",
        limit: 1
      }

      assert {:ok, {:new, "run"}} = MachineStore.operation({:reserve, claim}, server: store)
      %{holder: "run", generation: "run", store: store}
    end

    defp lists(ctx, holders) do
      entries = for {pid, status} <- holders, do: entry(pid, status)
      File.write!(Path.join(ctx.home, "list"), Jason.encode!(entries))
      assert {:ok, read} = ClaudeHost.agents(ctx.cli, ctx.opts)
      {ClaudeHost.live(read), ClaudeHost.held(read)}
    end

    defp entry(pid, status), do: %{"sessionId" => "session", "pid" => pid, "status" => status}

    defp claims(ctx, pid), do: ClaudeHost.claim(ctx.cli, "session", pid, ctx.opts)

    test "is what the harness answers of who has its sessions open", ctx do
      %{pgid: own} = started(ctx)
      cli = ctx.cli
      opts = [find_executable: fn "claude" -> cli end] ++ ctx.opts

      for {holders, answer} <- [
            {[{own, "busy"}], %{held: %{}, processes: []}},
            {[{own, "busy"}, {99, "idle"}],
             %{held: %{"session" => :quiet}, processes: [{"session", 99}]}}
          ] do
        lists(ctx, holders)
        assert Claude.holds(opts) == {:ok, answer}
      end

      File.write!(Path.join(ctx.home, "list"), "no list")
      assert Claude.holds(opts) == {:error, :agent_list_unavailable}
    end

    test "reads the session as free, and as another app's once one has it too", ctx do
      %{pgid: own} = stream = started(ctx)
      for word <- ~w(idle busy), do: assert({%{}, []} = lists(ctx, [{own, word}]))

      assert {%{"session" => :quiet}, [{"session", 99}]} =
               lists(ctx, [{own, "busy"}, {99, "idle"}])

      assert {%{"session" => :working}, [{"session", 99}]} =
               lists(ctx, [{own, "idle"}, {99, "busy"}])

      # Once it is gone, a process of that number is another app's.
      assert :ok = Native.close(stream, Process.monitor(stream.host))
      assert {%{"session" => :quiet}, [{"session", ^own}]} = lists(ctx, [{own, "idle"}])
    end

    test "lets a turn go in beside it, and beside no other app's", ctx do
      %{pgid: turn} = started(ctx)
      %{pgid: rename} = started(ctx)

      for {holders, answer} <- [
            {[{turn, "idle"}], :ok},
            {[{turn, "idle"}, {rename, "busy"}], :ok},
            {[{turn, "idle"}, {99, "idle"}], {:error, :held_elsewhere}},
            {[{turn, "idle"}, {99, "stopped"}], :ok},
            {[{turn, "idle"}, {99, "busy"}], {:error, :external_writer}},
            {[{turn, "idle"}, {99, "idle"}, {98, "busy"}], {:error, :external_writer}},
            {[{rename, "idle"}], {:error, :resume_unconfirmed}},
            {[], {:error, :resume_unconfirmed}}
          ] do
        lists(ctx, holders)
        assert claims(ctx, turn) == answer, inspect(holders)
      end
    end

    # Its list says `busy` of both; the file each process keeps of itself tells them apart.
    test "reads a session as at its prompt while only a command a turn left there runs", ctx do
      dir = Path.join(ctx.home, "config")
      ctx = %{ctx | opts: [claude_config_dir: dir] ++ ctx.opts}
      File.mkdir_p!(Path.join(dir, "sessions"))
      says = &File.write!(Path.join(dir, "sessions/99.json"), &1)
      file = &Jason.encode!(%{pid: 99, sessionId: &1, status: &2})
      # No file yet.
      assert {%{"session" => :working}, _held} = lists(ctx, [{99, "busy"}])

      for {said, hold} <- [
            {file.("session", "shell"), :quiet},
            {file.("session", "busy"), :working},
            {file.("session", "a word of a later version"), :working},
            {file.("another", "shell"), :working},
            {"{\"pid\":99,", :working},
            {"[]", :working}
          ] do
        says.(said)
        assert {%{"session" => ^hold}, [{"session", 99}]} = lists(ctx, [{99, "busy"}]), said
      end

      %{pgid: turn} = started(ctx)
      says.(file.("session", "shell"))
      lists(ctx, [{turn, "idle"}, {99, "busy"}])
      assert claims(ctx, turn) == {:error, :held_elsewhere}

      # Where the list tells more than the file, it counts.
      assert {%{"session" => :working}, _held} = lists(ctx, [{99, "waiting"}])
    end

    # Its words are not the owner's, and it works there as any other app does.
    test "counts a chat's or a job's run as at work in its session", ctx do
      %{pgid: run} = started(ctx, %{mode: "one_shot", source: "chat", lease: lease()})
      assert {%{"session" => :working}, [{"session", ^run}]} = lists(ctx, [{run, "busy"}])
    end
  end

  # What `get_settings` answers about Ultracode, Claude Code's own switch
  # for a session: whether it can be offered, whether it was asked for, and
  # whether it is in effect.
  test "the settings probe reads whether Claude Code offers Ultracode, and whether it is on",
       %{worker: worker} do
    probed = &Map.fetch!(probe(worker, &1, %{}), :ultracode)
    on = %{"ultracodeAvailable" => true, "ultracodeRequested" => true, "ultracode" => true}

    assert probed.(on) == true
    assert probed.(%{on | "ultracodeRequested" => false, "ultracode" => false}) == false
    # Asked for but not in effect is off.
    assert probed.(%{on | "ultracode" => false}) == false
    assert probed.(%{on | "ultracodeAvailable" => false}) == nil
    # An older Claude Code says nothing of it.
    assert probed.(%{}) == nil
  end

  # The facts are kept in memory for as long as they hold, and an owner's
  # settings may name a key: that they changed is all that is kept of them.
  test "the settings probe tells one set of settings from another without holding them", ctx do
    env = &%{"env" => %{"SOME_API_KEY" => &1}}
    keys = ~w(key-one key-one key-two)
    [first, again, other] = for key <- keys, do: probe(ctx.worker, %{}, env.(key))
    assert first == again
    assert first.config != other.config
    assert Map.delete(first, :config) == Map.delete(other, :config)
    for facts <- [first, other], do: refute(inspect(facts) =~ "key-")
  end

  # The owner's settings, whatever file they are in, as Claude Code has them in effect.
  test "the settings probe reads whether the owner's settings have fast mode on", %{
    worker: worker
  } do
    probed = &Map.fetch!(probe(worker, %{}, &1), :fast)
    assert probed.(%{"fastMode" => true}) == true

    for off <- [%{"fastMode" => false}, %{"fastMode" => nil}, %{}],
        do: assert(probed.(off) == false)
  end

  # What Claude Code 2.1.358 says of each, with invented names. Its own have no `source`.
  test "the settings probe keeps the commands it lists, but those Code does itself", %{
    worker: worker
  } do
    own = &%{"name" => &1, "description" => "Of its own", "argumentHint" => "", "builtin" => true}
    row = %{"name" => "orchard", "description" => "Count", "argumentHint" => "[row]"}
    added = Map.merge(row, %{"source" => "user", "aliases" => ["pears"]})
    taken = ~w(model effort rename clear fast __remote-workflow workflow-launch-exec)
    rows = [own.("compact")] ++ Enum.map(taken, own) ++ [added, %{"description" => "No name"}]

    assert %{commands: [compact, orchard]} = probe(worker, %{}, %{}, rows)
    assert %{name: "compact", kind: "command", insert: "/compact "} = compact
    refute is_map_key(compact, :hint) or is_map_key(compact, :source)
    assert %{name: "orchard", kind: "skill", source: "user", hint: "[row]"} = orchard
    assert orchard.insert == "/orchard "

    assert %{commands: []} = probe(worker, %{}, %{}, [])
    # One from before it listed them says nothing of any.
    refute is_map_key(probe(worker, %{}, %{}, nil), :commands)
  end

  # Claude Code reports a mode of its own where the settings name none, so only the settings
  # tell one that the owner set. Nothing else of them is held, and the menu is the same.
  test "the settings probe reads the mode the owner's settings name, and that they name none",
       ctx do
    settings = &%{"permissions" => Map.merge(%{"allow" => ["Read(//orchard/**)"]}, &1)}
    probed = &probe(ctx.worker, %{}, settings.(&1))
    none = probed.(%{})
    assert %{"mode" => "manual", "set_mode" => nil} = none.config
    assert probe(ctx.worker, %{}, %{}).config["set_mode"] == nil
    assert probed.(%{"defaultMode" => nil}).config["set_mode"] == nil

    # Auto is for the models that have it, and this Claude Code lists none.
    for {word, mode, alone} <- [
          {"default", "manual", [%{}]},
          {"manual", "manual", [%{}]},
          {"plan", "plan", [%{}]},
          {"acceptEdits", "acceptEdits", [%{}]},
          {"auto", "auto", []},
          {"bypassPermissions", "bypassPermissions", [%{}]}
        ] do
      facts = probed.(%{"defaultMode" => word})
      assert %{"mode" => "manual", "set_mode" => ^mode} = facts.config
      assert Claude.permission_choices(facts) == Claude.permission_choices(none)
      assert Claude.unattended(facts, nil) == alone
      refute inspect(facts) =~ "orchard"
    end

    assert Claude.unattended(none, nil) == [%{"mode" => "acceptEdits"}]
  end

  defp probe(worker, applied, effective, commands \\ nil) do
    home = SafeRm.make_tmp_dir!("code-claude-probe")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    cli = Path.join(home, "claude")
    File.write!(cli, settings_script())
    File.chmod!(cli, 0o700)
    applied = Map.merge(%{"model" => "meadow-5-2", "effort" => "low"}, applied)
    File.write!(Path.join(home, "applied"), Jason.encode!(applied))
    File.write!(Path.join(home, "effective"), Jason.encode!(effective))
    File.write!(Path.join(home, "commands"), Jason.encode!(commands))
    opts = [worker: worker, home: home, user: "fixture", path: "/bin:/usr/bin"]
    opts = Keyword.put(opts, :claude_config_dir, Path.join(home, "claude-state"))
    assert {:ok, facts} = ClaudeHost.probe(%{cwd: home}, cli, opts)
    facts
  end

  defp settings_script do
    ~S"""
    #!/bin/sh
    set -eu
    while IFS= read -r line; do
      id=$(printf '%s' "$line" | sed -E 's/.*"request_id":"([^"]+)".*/\1/')
      case "$line" in
        *'"subtype":"initialize"'*) body=$(printf '{"models":[],"current_permission_mode":"default","commands":%s}' "$(cat "$HOME/commands")") ;;
        *'"subtype":"get_settings"'*) body=$(printf '{"applied":%s,"effective":%s}' "$(cat "$HOME/applied")" "$(cat "$HOME/effective")") ;;
      esac
      printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":%s}}\n' "$id" "$body"
    done
    """
  end

  # Claude Code's list of rules has no way to write a parenthesis inside one,
  # so a file under such a folder has no rule and Claude Code asks for it.
  test "a turn's files each have a rule of their own, and none that a path could end early" do
    assert ClaudeHost.readable([]) == []

    assert ClaudeHost.readable(["/home/copies/t1/a, b.txt", "/home/copies/t1/c.md"]) ==
             ["--allowedTools", "Read(//home/copies/t1/a, b.txt)", "Read(//home/copies/t1/c.md)"]

    assert ClaudeHost.readable(["/disk (2)/copies/t1/a,Bash,b.txt", "/home/copies/t1/c.md"]) ==
             ["--allowedTools", "Read(//home/copies/t1/c.md)"]

    for path <- ["/disk (2)/t1/a,Bash,b.txt", "/t1/a),Bash,Read(b.txt", "/t1/a(b.txt"],
        do: assert(ClaudeHost.readable([path]) == [])
  end

  # A session at work takes a message from another of the owner's Claude Code
  # sessions, whatever the CLI's own settings say of a headless one.
  test "a launch says Ultracode on or off wherever Claude Code offers it, and nothing elsewhere" do
    open = %{"crossSessionInbound" => "accept"}
    assert settings(%{ultracode: true}) == [Map.put(open, "ultracode", true)]
    assert settings(%{ultracode: false}) == [Map.put(open, "ultracode", false)]
    assert settings(%{ultracode: nil}) == [open]
  end

  test "a launch says fast mode on or off for a model that has it, and nothing for another" do
    open = %{"crossSessionInbound" => "accept"}
    for on <- [true, false], do: assert(settings(%{fast: on}) == [Map.put(open, "fastMode", on)])
    assert settings(%{fast: nil}) == [open]
    both = Map.merge(open, %{"ultracode" => false, "fastMode" => true})
    assert settings(%{fast: true, ultracode: false}) == [both]
  end

  # A turn goes on in one of them once its plan is approved (`FermixCoding.Claude.Approvals`).
  test "a launch names the modes of the menu that a plan can be approved into" do
    auto = %{model: "swift", resolved: "swift", auto: true}
    plain = %{model: "slow", resolved: "slow", auto: false}
    opts = [home: "/nonexistent-home", path: "/bin:/usr/bin", user: "fixture"]
    task = %{native_id: nil, cwd: "/work"}

    for {auto?, model, modes} <- [
          {true, "swift", ~w(acceptEdits auto)},
          {true, "slow", ~w(acceptEdits)},
          {false, "slow", ~w(acceptEdits)},
          # The menu leaves it out, whatever the model could do.
          {false, "swift", ~w(acceptEdits)}
        ] do
      host = Map.merge(@host, %{auto: auto?, models: [auto, plain]})
      chosen = %{@selected | model: model}
      assert {:ok, plan} = ClaudeHost.plan(task, host, chosen, opts)
      assert plan.modes_after_plan == modes
    end
  end

  # The flag takes every word up to the next flag, so one always follows the last folder.
  test "a launch names each folder the session works in beside its own, and another flag after" do
    for none <- [%{}, %{extra_folders: nil}, %{extra_folders: []}],
        do: refute("--add-dir" in launched(none))

    argv = launched(%{extra_folders: ["/shelves", "/labels, north"]})
    first = Enum.find_index(argv, &(&1 == "--add-dir"))

    assert ["--add-dir", "/shelves", "--add-dir", "/labels, north", "--" <> _ | _] =
             Enum.drop(argv, first)
  end

  defp settings(positions) do
    for ["--settings", json] <- Enum.chunk_every(launched(positions), 2, 1),
        do: Jason.decode!(json)
  end

  defp launched(chosen) do
    opts = [home: "/nonexistent-home", path: "/bin:/usr/bin", user: "fixture"]
    task = %{native_id: "source-id", cwd: "/work"}
    assert {:ok, %{argv: argv}} = ClaudeHost.plan(task, @host, Map.merge(@selected, chosen), opts)
    argv
  end
end
