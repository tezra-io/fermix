defmodule FermixCore.Coding.AgentFactsTest do
  # The profile, the program and the administrator's files below are real
  # files of a throwaway machine, so each change is noticed as in use.
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.AccountCheck
  alias FermixCore.Coding.Executor.AgentFacts
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.SafeRm

  @fresh_s 600
  @listed_s 60

  setup do
    tmp = SafeRm.make_tmp_dir!("agent-facts")
    on_exit(fn -> SafeRm.rm_rf!(tmp) end)
    {:ok, root} = PathPolicy.resolve_links(tmp)
    for vendor <- ~w(codex claude), do: write(root, "bin/#{vendor}", "the first program")
    registry = :"agent_facts_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    {:ok, _} = Registry.register(registry, {:index, "home", "main"}, :desktop)
    clock = :atomics.new(1, [])
    :atomics.put(clock, 1, 1_000)

    server =
      start_supervised!({AgentFacts, name: nil, now: fn -> :atomics.get(clock, 1) end})

    said = start_supervised!({Agent, fn -> {:ok, facts("alpha")} end})
    test = self()

    inspect_agent = fn task, _opts ->
      send(test, {:read, self(), task})
      Agent.get(said, & &1)
    end

    scope = %{
      home: "home",
      owner: "main",
      executor_id: "lab",
      opts: [
        agent_facts: server,
        account_check: start_supervised!({AccountCheck, name: nil}),
        registry: registry,
        inspect_agent: inspect_agent
      ]
    }

    vendor = [
      find_executable: &Path.join([root, "bin", &1]),
      codex_home: Path.join(root, "codex"),
      claude_config_dir: Path.join(root, "claude"),
      system_root: Path.join(root, "system"),
      user: "wren"
    ]

    work = Path.join(root, "work")
    File.mkdir_p!(Path.join(work, ".git"))
    ctx = %{root: root, scope: scope, vendor: vendor, server: server, said: said, clock: clock}
    Map.merge(ctx, %{codex: task("codex", work), claude: task("claude", work)})
  end

  defp facts(model), do: %{version: "1.2.3", models: [%{model: model}], config: %{}}

  defp task(agent, dir) do
    %{
      agent: agent,
      folder_id: "folder",
      root: dir,
      cwd: dir,
      account_id: "wren@example.test",
      cli_version: "1.2.3",
      fingerprint: "project-1"
    }
  end

  defp write(root, path, text) do
    file = Path.join(root, path)
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, text)
  end

  defp current(ctx, task), do: AgentFacts.current(ctx.scope, task, ctx.vendor)
  defp listed(ctx), do: AgentFacts.listed(ctx.scope, ctx.claude, ctx.vendor)

  defp listing(names),
    do: {:ok, Map.put(facts("alpha"), :commands, for(name <- names, do: %{name: name}))}

  defp say(ctx, answer), do: Agent.update(ctx.said, fn _ -> answer end)
  defp reads(ctx), do: map_size(:sys.get_state(ctx.server).reads)

  # An asker is answered before the answer's own time is read, so the clock moves
  # only once the server is done with it.
  defp later(ctx, seconds) do
    _done = :sys.get_state(ctx.server)
    :atomics.add(ctx.clock, 1, seconds)
  end

  # The read a stale answer starts behind it has ended, its answer taken.
  defp settled(ctx) do
    assert_receive {:read, reader, _task}
    ref = Process.monitor(reader)
    assert_receive {:DOWN, ^ref, :process, ^reader, _}
    assert reads(ctx) == 0
  end

  # A CLI that answers each read only once the test lets it.
  defp held(ctx) do
    test = self()

    inspect_agent = fn task, _opts ->
      send(test, {:read, self(), task})

      receive do
        {:answer, answer} -> answer
      after
        10_000 -> raise "the test never answered the read"
      end
    end

    put_in(ctx.scope.opts[:inspect_agent], inspect_agent)
  end

  test "an answer is given again without asking the CLI", ctx do
    for task <- [ctx.codex, ctx.claude] do
      agent = task.agent
      assert {:ok, %{models: [%{model: "alpha"}]}} = current(ctx, task)
      assert_received {:read, _, %{agent: ^agent}}
      say(ctx, {:ok, facts("beta")})
      assert {:ok, %{models: [%{model: "alpha"}]}} = current(ctx, task)
      refute_received {:read, _, _}
      say(ctx, {:ok, facts("alpha")})
    end
  end

  # A view goes by the account the CLI was last found on. When a check finds it
  # on another before the CLI has answered, the answer may be that account's.
  test "what the CLI says once it is on another account is not kept for the one before", ctx do
    signed_in = fn account ->
      found = %{vendor: "claude", ready: true, state: :ready, account_id: account}
      opts = [check: fn _, _ -> found end] ++ ctx.scope.opts
      assert ^found = AccountCheck.ask({"home", "main", "claude"}, ctx.vendor, opts)
    end

    slow = held(ctx)
    asker = Task.async(fn -> current(slow, ctx.claude) end)
    assert_receive {:read, reader, _task}
    signed_in.("other@example.test")
    send(reader, {:answer, {:ok, facts("beta")}})
    # Whoever waited for it is answered all the same.
    assert {:ok, %{models: [%{model: "beta"}]}} = Task.await(asker, 10_000)

    signed_in.(ctx.claude.account_id)
    # Back on the first account, its choices are asked for, and kept.
    for _ <- 1..2 do
      assert {:ok, %{models: [%{model: "alpha"}]}} = current(ctx, ctx.claude)
    end

    assert_received {:read, _, _}
    refute_received {:read, _, _}
  end

  # One answer serves every session of its folder, so nothing of a session
  # may reach the CLI that gives it.
  test "the CLI is asked of the folder alone, whichever session asks", ctx do
    session = Map.merge(ctx.codex, %{task_id: "t1", native_id: "native-1", model: "gamma"})
    assert {:ok, _} = current(ctx, session)
    assert_received {:read, _, asked}
    assert Enum.sort(Map.keys(asked)) == ~w(agent cli_version cwd folder_id root)a
    assert {:ok, _} = current(ctx, %{session | task_id: "t2", native_id: "native-2"})
    refute_received {:read, _, _}
  end

  for {what, agent, path} <- [
        {"the Codex program", :codex, "bin/codex"},
        {"the Codex sign-in file", :codex, "codex/auth.json"},
        {"the owner's Codex settings", :codex, "codex/config.toml"},
        {"the machine's Codex settings", :codex, "system/etc/codex/config.toml"},
        {"the managed Codex settings", :codex, "system/etc/codex/managed_config.toml"},
        {"the Codex requirements", :codex, "system/etc/codex/requirements.toml"},
        {"a Codex configuration profile", :codex,
         "system/Library/Managed Preferences/com.openai.codex.plist"},
        {"the user's Codex configuration profile", :codex,
         "system/Library/Managed Preferences/wren/com.openai.codex.plist"},
        {"the Claude Code program", :claude, "bin/claude"},
        {"the Claude Code sign-in file", :claude, "claude/.credentials.json"},
        {"the owner's Claude Code settings", :claude, "claude/settings.json"},
        {"the settings Claude Code fetched", :claude, "claude/remote-settings.json"},
        {"the managed Claude Code settings on a Mac", :claude,
         "system/Library/Application Support/ClaudeCode/managed-settings.json"},
        {"a managed Claude Code drop-in on a Mac", :claude,
         "system/Library/Application Support/ClaudeCode/managed-settings.d/20-modes.json"},
        {"the managed Claude Code settings on Linux", :claude,
         "system/etc/claude-code/managed-settings.json"},
        {"a managed Claude Code drop-in on Linux", :claude,
         "system/etc/claude-code/managed-settings.d/20-modes.json"},
        {"a Claude Code configuration profile", :claude,
         "system/Library/Managed Preferences/com.anthropic.claudecode.plist"},
        {"the user's Claude Code configuration profile", :claude,
         "system/Library/Managed Preferences/wren/com.anthropic.claudecode.plist"}
      ] do
    test "a change of #{what} asks the CLI again, once", ctx do
      task = ctx[unquote(agent)]
      assert {:ok, _} = current(ctx, task)
      assert_received {:read, _, _}
      write(ctx.root, unquote(path), "something the first answer was not read from")
      say(ctx, {:ok, facts("beta")})
      assert {:ok, %{models: [%{model: "beta"}]}} = current(ctx, task)
      assert_received {:read, _, _}
      assert {:ok, _} = current(ctx, task)
      refute_received {:read, _, _}
    end
  end

  # Claude Code writes the settings it fetched again at a sync, most often as
  # they were. Here in a new file, whose stat differs without waiting for a
  # clock; Claude Code writes in place, and only the file's times change.
  for {what, agent, path} <- [
        {"the settings Claude Code fetched", :claude, "claude/remote-settings.json"},
        {"the managed Claude Code settings on Linux", :claude,
         "system/etc/claude-code/managed-settings.json"},
        {"the machine's Codex settings", :codex, "system/etc/codex/config.toml"}
      ] do
    test "#{what} written again as they were keep the answer", ctx do
      task = ctx[unquote(agent)]
      write(ctx.root, unquote(path), "{}")
      assert {:ok, _} = current(ctx, task)
      assert_received {:read, _, _}
      write(ctx.root, unquote(path) <> ".new", "{}")
      file = Path.join(ctx.root, unquote(path))
      before = File.stat!(file).inode
      File.rename!(file <> ".new", file)
      assert File.stat!(file).inode != before
      assert {:ok, _} = current(ctx, task)
      refute_received {:read, _, _}
    end
  end

  test "another account, version, project settings or folder asks the CLI again", ctx do
    assert {:ok, _} = current(ctx, ctx.claude)
    assert_received {:read, _, _}

    for change <- [
          %{account_id: "lark@example.test"},
          %{cli_version: "1.2.4"},
          %{fingerprint: "project-2"},
          %{folder_id: "inner", cwd: Path.join(ctx.claude.cwd, "inner")}
        ] do
      assert {:ok, _} = current(ctx, Map.merge(ctx.claude, change))
      assert_received {:read, _, _}
    end

    # The other owner's CLI is not this one's.
    other = put_in(ctx.scope.owner, "guest")
    assert {:ok, _} = current(other, ctx.claude)
    assert_received {:read, _, _}

    # Each is kept beside the first, which none of them replaced.
    assert {:ok, _} = current(ctx, ctx.claude)
    refute_received {:read, _, _}
  end

  test "a failure is given and never kept", ctx do
    for reason <- [:unverified_cli, :worker_unavailable] do
      say(ctx, {:error, reason})
      assert {:error, ^reason} = current(ctx, ctx.codex)
      assert_received {:read, _, _}
    end

    say(ctx, {:ok, facts("alpha")})
    assert {:ok, _} = current(ctx, ctx.codex)
    assert_received {:read, _, _}
  end

  test "a read that crashes fails its askers and the next one asks again", ctx do
    crashing = put_in(ctx.scope.opts[:inspect_agent], fn _, _ -> raise "no answer" end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :operation_failed} = current(crashing, ctx.codex)
      end)

    assert log =~ "Coding harness facts were not read, their reader stopped: it crashed"
    assert {:ok, _} = current(ctx, ctx.codex)
    assert_received {:read, _, _}
  end

  test "everyone who asks at once waits for one read, which outlives the first asker", ctx do
    slow = held(ctx)
    first = start_supervised!({Task, fn -> current(slow, ctx.codex) end}, id: :first)
    assert_receive {:read, reader, _}
    others = for _ <- 1..3, do: Task.async(fn -> current(slow, ctx.codex) end)
    waiting(ctx, 4)
    ref = Process.monitor(first)
    :ok = stop_supervised(:first)
    assert_receive {:DOWN, ^ref, :process, ^first, _}
    send(reader, {:answer, {:ok, facts("alpha")}})
    for asker <- others, do: assert({:ok, %{version: "1.2.3"}} = Task.await(asker, 10_000))
    refute_received {:read, _, _}
  end

  # Until `n` askers wait for the one read under way.
  defp waiting(ctx, n, left \\ 1_000)
  defp waiting(_ctx, n, 0), do: flunk("#{n} askers never waited for one read")

  defp waiting(ctx, n, left) do
    case Map.values(:sys.get_state(ctx.server).reads) do
      [%{waiting: askers}] when length(askers) == n ->
        :ok

      _ ->
        Process.sleep(10)
        waiting(ctx, n, left - 1)
    end
  end

  test "an answer past ten minutes is given, and one that differs behind it is told once", ctx do
    assert {:ok, given} = current(ctx, ctx.codex)
    assert_received {:read, _, _}
    say(ctx, {:ok, facts("beta")})

    later(ctx, @fresh_s)
    assert {:ok, ^given} = current(ctx, ctx.codex)
    assert reads(ctx) == 0

    later(ctx, 1)
    assert {:ok, ^given} = current(ctx, ctx.codex)
    settled(ctx)
    assert_received {:coding_options, "lab", "codex", "folder"}

    # It is what the next one is given, as new as any.
    assert {:ok, %{models: [%{model: "beta"}]}} = current(ctx, ctx.codex)
    assert reads(ctx) == 0
    refute_received {:coding_options, _, _, _}
  end

  test "an old answer the CLI gives again tells no one, and is new again", ctx do
    assert {:ok, given} = current(ctx, ctx.codex)
    assert_received {:read, _, _}
    later(ctx, @fresh_s + 1)
    assert {:ok, ^given} = current(ctx, ctx.codex)
    settled(ctx)
    assert {:ok, ^given} = current(ctx, ctx.codex)
    assert reads(ctx) == 0
    refute_received {:coding_options, _, _, _}
  end

  test "an old answer is read again by one read however many ask, and stands when it fails",
       ctx do
    assert {:ok, given} = current(ctx, ctx.codex)
    assert_received {:read, _, _}
    later(ctx, @fresh_s + 1)
    slow = held(ctx)
    for _ <- 1..3, do: assert({:ok, ^given} = current(slow, ctx.codex))
    assert reads(ctx) == 1
    assert_receive {:read, reader, _}
    ref = Process.monitor(reader)
    send(reader, {:answer, {:error, :unverified_cli}})
    assert_receive {:DOWN, ^ref, :process, ^reader, _}

    # Still old, so whoever asks next has the CLI asked again.
    assert {:ok, ^given} = current(ctx, ctx.codex)
    settled(ctx)
    refute_received {:coding_options, _, _, _}
  end

  # The computer's clock was set back: how old the answer is cannot be told.
  test "an answer from the future is read again", ctx do
    assert {:ok, given} = current(ctx, ctx.codex)
    assert_received {:read, _, _}
    later(ctx, -1)
    assert {:ok, ^given} = current(ctx, ctx.codex)
    settled(ctx)
  end

  test "answers of a CLI a turn proved wrong are dropped, one being read among them", ctx do
    inner = %{ctx.codex | folder_id: "inner"}
    assert {:ok, _} = current(ctx, ctx.codex)
    assert {:ok, _} = current(ctx, ctx.claude)
    assert_received {:read, _, _}
    assert_received {:read, _, _}
    slow = held(ctx)
    asker = Task.async(fn -> current(slow, inner) end)
    assert_receive {:read, reader, %{folder_id: "inner"}}

    :ok = AgentFacts.forget({"home", "main", "codex"}, ctx.scope.opts)
    # Its asker is still answered.
    send(reader, {:answer, {:ok, facts("alpha")}})
    assert {:ok, _} = Task.await(asker, 10_000)

    for task <- [ctx.codex, inner] do
      assert {:ok, _} = current(ctx, task)
      assert_received {:read, _, _}
    end

    assert {:ok, _} = current(ctx, ctx.claude)
    refute_received {:read, _, _}
  end

  # Some programs say what can be chosen only as they open a session, so what their harness
  # answers is made of what was kept of that.
  test "an answer rests on what the program last offered, which its harness is given", ctx do
    offered = &Map.put(ctx.codex, :offered, [%{"kind" => "model", "value" => &1}])
    assert {:ok, _} = current(ctx, offered.("first"))
    assert_received {:read, _, %{offered: [%{"value" => "first"}]}}
    say(ctx, {:ok, facts("beta")})

    assert {:ok, %{models: [%{model: "beta"}]}} = current(ctx, offered.("second"))
    assert_received {:read, _, %{offered: [%{"value" => "second"}]}}
    assert {:ok, %{models: [%{model: "beta"}]}} = current(ctx, offered.("second"))
    assert {:ok, %{models: [%{model: "alpha"}]}} = current(ctx, offered.("first"))
    refute_received {:read, _, _}
  end

  # Their menus show at once because a kept answer is found by what it rests on.
  test "an answer of a harness that is offered nothing so rests on what it always did", ctx do
    for task <- [ctx.codex, ctx.claude] do
      assert {:ok, _} = current(ctx, Map.put(task, :offered, nil))
      assert_received {:read, _, asked}
      refute is_map_key(asked, :offered)
      assert {:ok, _} = current(ctx, task)
      refute_received {:read, _, _}
    end

    parts = ~w(account executor_id folder folder_id profile project settings version whose)a
    keys = Map.keys(:sys.get_state(ctx.server).kept)
    assert [parts, parts] == Enum.map(keys, &Enum.sort(Map.keys(&1)))
  end

  test "answers a program has gone back on are told of once for each folder, and dropped", ctx do
    inner = %{ctx.codex | folder_id: "inner"}
    newer = %{ctx.codex | cli_version: "1.2.4"}
    for task <- [ctx.codex, newer, ctx.claude], do: assert({:ok, _} = current(ctx, task))
    for _ <- 1..3, do: assert_received({:read, _, _})
    slow = held(ctx)
    asker = Task.async(fn -> current(slow, inner) end)
    assert_receive {:read, reader, %{folder_id: "inner"}}

    :ok = AgentFacts.outdated({"home", "main", "codex"}, ctx.scope.opts)
    assert reads(ctx) == 1
    assert_received {:coding_options, "lab", "codex", "folder"}
    assert_received {:coding_options, "lab", "codex", "inner"}
    refute_received {:coding_options, _, _, _}

    send(reader, {:answer, {:ok, facts("alpha")}})
    assert {:ok, _} = Task.await(asker, 10_000)

    for task <- [ctx.codex, inner] do
      assert {:ok, _} = current(ctx, task)
      assert_received {:read, _, _}
    end

    assert {:ok, _} = current(ctx, ctx.claude)
    refute_received {:read, _, _}

    # With no answer given there is nobody to tell.
    :ok = AgentFacts.outdated({"home", "guest", "codex"}, ctx.scope.opts)
    assert reads(ctx) == 0
    refute_received {:coding_options, _, _, _}
  end

  describe "the commands the CLI lists" do
    setup ctx do
      say(ctx, listing(["orchard"]))
      assert {:ok, %{commands: [%{name: "orchard"}]}} = listed(ctx)
      assert_received {:read, _, _}
      :ok
    end

    # The app that is told reads the list again at once, which must not start the CLI once more.
    test "are given as kept and asked for again behind it, but not straight after", ctx do
      say(ctx, listing(["orchard", "crates"]))
      later(ctx, @listed_s)
      assert {:ok, %{commands: [_]}} = listed(ctx)
      assert reads(ctx) == 0

      later(ctx, 1)
      assert {:ok, %{commands: [_]}} = listed(ctx)
      settled(ctx)
      assert_received {:coding_commands, "lab", "claude", "folder"}

      assert {:ok, %{commands: [_, %{name: "crates"}]}} = listed(ctx)
      assert reads(ctx) == 0
      refute_received {:coding_commands, _, _, _}
      # No choice rests on them, so the menus stand.
      refute_received {:coding_options, _, _, _}
    end

    test "are told of by themselves, and so are the choices", ctx do
      {:ok, facts} = listing(["orchard"])
      say(ctx, {:ok, %{facts | models: [%{model: "beta"}]}})
      later(ctx, @listed_s + 1)
      assert {:ok, _} = listed(ctx)
      settled(ctx)
      assert_received {:coding_options, "lab", "claude", "folder"}
      refute_received {:coding_commands, _, _, _}

      # One that says nothing of them this once has failed to, so the earlier list stands.
      say(ctx, {:ok, Map.delete(%{facts | models: [%{model: "gamma"}]}, :commands)})
      later(ctx, @listed_s + 1)
      assert {:ok, _} = listed(ctx)
      settled(ctx)
      assert_received {:coding_options, "lab", "claude", "folder"}
      refute_received {:coding_commands, _, _, _}
      assert {:ok, %{commands: [%{name: "orchard"}], models: [%{model: "gamma"}]}} = listed(ctx)
    end

    # Each process of Claude Code's says so once, seconds after it started, and nearly always with
    # the list as it was.
    test "are read at the next asking once a session reported, and told of only if they differ",
         ctx do
      assert {:ok, _} = current(ctx, ctx.codex)
      inner = %{ctx.claude | folder_id: "inner"}
      assert {:ok, _} = current(ctx, inner)
      for _ <- 1..2, do: assert_received({:read, _, _})

      # A report starts nothing and tells nobody, nor does it age the menus.
      :ok = AgentFacts.relisted(ctx.scope, "claude", "folder")
      for task <- [ctx.codex, inner, ctx.claude], do: assert({:ok, _} = current(ctx, task))
      assert reads(ctx) == 0
      refute_received {:read, _, _}
      refute_received {:coding_commands, _, _, _}

      say(ctx, listing(["orchard", "crates"]))
      assert {:ok, %{commands: [_]}} = listed(ctx)
      settled(ctx)
      assert_received {:coding_commands, "lab", "claude", "folder"}
      refute_received {:coding_options, _, _, _}
      assert {:ok, %{commands: [_, _]}} = listed(ctx)
      assert reads(ctx) == 0
      refute_received {:coding_commands, _, _, _}
    end

    test "start the program once at most for forty reports that bring nothing new", ctx do
      for _ <- 1..40 do
        :ok = AgentFacts.relisted(ctx.scope, "claude", "folder")
        assert reads(ctx) == 0
        # The app reads the list as often as it is told of another one.
        if told?(), do: listed(ctx)
      end

      assert {:ok, %{commands: [_]}} = listed(ctx)
      settled(ctx)
      for _ <- 1..3, do: assert({:ok, %{commands: [_]}} = listed(ctx))
      assert reads(ctx) == 0
      refute_received {:read, _, _}
      refute told?()
    end

    defp told? do
      receive do
        {:coding_commands, _, _, _} -> true
      after
        0 -> false
      end
    end

    # What is being read then may be the list from before the change.
    test "that a session reported on while they were read are read once more", ctx do
      later(ctx, @listed_s + 1)
      slow = held(ctx)
      assert {:ok, _} = AgentFacts.listed(slow.scope, ctx.claude, ctx.vendor)
      assert_receive {:read, reader, _}
      :ok = AgentFacts.relisted(ctx.scope, "claude", "folder")
      ref = Process.monitor(reader)
      send(reader, {:answer, listing(["orchard"])})
      assert_receive {:DOWN, ^ref, :process, ^reader, _}
      assert reads(ctx) == 0

      assert {:ok, _} = listed(ctx)
      settled(ctx)
      assert {:ok, _} = listed(ctx)
      assert reads(ctx) == 0
    end

    # They are the owner's words, and a crash's report goes to the log.
    test "are in no report of this process", ctx do
      assert inspect(:sys.get_state(ctx.server)) =~ "orchard"
      refute inspect(:sys.get_status(ctx.server), limit: :infinity) =~ "orchard"
      message = {make_ref(), {listing(["orchard"]), true}}
      refute inspect(AgentFacts.format_status(%{message: message})) =~ "orchard"
      assert AgentFacts.format_status(%{reason: :normal}) == %{reason: :normal}
    end
  end

  # Some programs are never asked for their list: each session of one says it. What its harness
  # reads in a folder has none then.
  describe "a list that a session's program said" do
    defp says(ctx, names, agent \\ "claude", folder \\ "folder") do
      :ok = AgentFacts.relisted(ctx.scope, agent, folder, for(name <- names, do: %{name: name}))
      assert reads(ctx) == 0
    end

    defp names(answer) do
      assert {:ok, facts} = answer
      facts[:commands] && Enum.map(facts.commands, & &1.name)
    end

    test "is on each answer kept of its folder, and told where it is another one", ctx do
      say(ctx, listing([]))
      newer = %{ctx.claude | cli_version: "1.2.4"}
      inner = %{ctx.claude | folder_id: "inner"}
      tasks = [ctx.claude, newer, inner, ctx.codex]
      for task <- tasks, do: assert(names(current(ctx, task)) == [])
      for _ <- tasks, do: assert_received({:read, _, _})

      says(ctx, ["prune"])
      assert_received {:coding_commands, "lab", "claude", "folder"}
      assert Enum.map(tasks, &names(current(ctx, &1))) == [["prune"], ["prune"], [], []]

      # There is nothing newer to ask for, and the same list again is no other one.
      assert names(listed(ctx)) == ["prune"]
      says(ctx, ["prune"])
      assert reads(ctx) == 0
      refute_received {:read, _, _}
      refute_received {:coding_commands, _, _, _}

      says(ctx, ["sow", "prune"])
      assert_received {:coding_commands, "lab", "claude", "folder"}
      assert names(listed(ctx)) == ["sow", "prune"]
      refute_received {:coding_commands, _, _, _}
      # No choice rests on it.
      refute_received {:coding_options, _, _, _}
    end

    # Its program offers what can be chosen just before, which drops what was kept.
    test "is told where no answer is kept, the first one too", ctx do
      says(ctx, [])
      refute_received {:coding_commands, _, _, _}
      says(ctx, ["prune"])
      assert_received {:coding_commands, "lab", "claude", "folder"}
      says(ctx, ["prune"])
      refute_received {:coding_commands, _, _, _}
      says(ctx, [])
      assert_received {:coding_commands, "lab", "claude", "folder"}

      # An app that was refused a list there hears that there is one now, if an empty one.
      assert names(current(ctx, %{ctx.claude | folder_id: "inner"})) == nil
      says(ctx, [], "claude", "inner")
      assert_received {:coding_commands, "lab", "claude", "inner"}
    end

    test "stands over what is read there later, whatever that answer rests on", ctx do
      says(ctx, ["prune"])
      assert_received {:coding_commands, _, _, _}

      for {answer, project} <- [{{:ok, facts("alpha")}, "project-1"}, {listing([]), "project-2"}] do
        say(ctx, answer)
        assert names(current(ctx, %{ctx.claude | fingerprint: project})) == ["prune"]
        assert_received {:read, _, _}
        later(ctx, @fresh_s + 1)
        assert names(current(ctx, %{ctx.claude | fingerprint: project})) == ["prune"]
        settled(ctx)
        assert names(current(ctx, %{ctx.claude | fingerprint: project})) == ["prune"]
      end

      for gone <- [&AgentFacts.forget/2, &AgentFacts.outdated/2] do
        :ok = gone.({"home", "main", "claude"}, ctx.scope.opts)
        assert names(current(ctx, ctx.claude)) == ["prune"]
        assert_received {:read, _, _}
      end

      refute_received {:coding_commands, _, _, _}
      assert names(current(ctx, %{ctx.claude | folder_id: "inner"})) == []
      other = put_in(ctx.scope.owner, "guest")
      assert names(current(other, ctx.claude)) == []
    end

    test "is in the answer of a read that it came during, for whoever waited too", ctx do
      slow = held(ctx)
      asker = Task.async(fn -> AgentFacts.listed(slow.scope, ctx.claude, ctx.vendor) end)
      assert_receive {:read, reader, _}
      :ok = AgentFacts.relisted(ctx.scope, "claude", "folder", [%{name: "prune"}])
      assert reads(ctx) == 1
      send(reader, {:answer, listing([])})
      assert names(Task.await(asker, 10_000)) == ["prune"]
      assert names(listed(ctx)) == ["prune"]
      assert reads(ctx) == 0
      refute_received {:read, _, _}
    end

    # It is the owner's words too, and the message that brings it could be the one that crashed.
    test "is in no report of this process", ctx do
      says(ctx, ["prune"])
      assert inspect(:sys.get_state(ctx.server)) =~ "prune"
      refute inspect(:sys.get_status(ctx.server), limit: :infinity) =~ "prune"

      assert %{state: %{lists: 1}} =
               AgentFacts.format_status(%{state: :sys.get_state(ctx.server)})

      subject = %{whose: {"home", "main", "claude"}, executor_id: "lab", folder_id: "folder"}
      message = {:"$gen_cast", {:relisted, subject, [%{name: "prune"}], nil}}
      refute inspect(AgentFacts.format_status(%{message: message})) =~ "prune"
    end

    test "is kept for 32 folders at most, the one asked for longest ago going first", ctx do
      folder = &"folder-#{&1}"
      for n <- 1..32, do: says(ctx, ["prune"], "codex", folder.(n))
      # The first is asked for again, so the second is the oldest.
      assert names(current(ctx, %{ctx.codex | folder_id: folder.(1)})) == ["prune"]
      says(ctx, ["prune"], "codex", folder.(33))
      assert map_size(:sys.get_state(ctx.server).lists) == 32

      for {n, kept} <- [{1, ["prune"]}, {2, nil}, {3, ["prune"]}, {33, ["prune"]}],
          do: assert(names(current(ctx, %{ctx.codex | folder_id: folder.(n)})) == kept)
    end
  end

  test "at most 32 answers are kept, the one asked for longest ago going first", ctx do
    folder = &%{ctx.codex | folder_id: "folder-#{&1}"}
    for n <- 1..32, do: assert({:ok, _} = current(ctx, folder.(n)))
    # The first is asked for again, so the second is the oldest.
    assert {:ok, _} = current(ctx, folder.(1))
    for _ <- 1..32, do: assert_received({:read, _, _})
    refute_received {:read, _, _}

    assert {:ok, _} = current(ctx, folder.(33))
    assert_received {:read, _, _}
    assert map_size(:sys.get_state(ctx.server).kept) == 32
    assert {:ok, _} = current(ctx, folder.(1))
    refute_received {:read, _, _}
    assert {:ok, _} = current(ctx, folder.(2))
    assert_received {:read, _, _}
  end
end
