defmodule FermixCore.Coding.SessionLimitTest do
  # A probe's whole-session limit covers every reply it may wait for, then its
  # close, so the limit never ends a session before its own reply waits do.
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.CodexRPC
  alias FermixCore.Coding.Executor.History
  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Executor.Options
  alias FermixCore.Coding.Executor.Provider
  alias FermixCore.Coding.Executor.Rename
  alias FermixCore.Coding.Executor.Sources
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixTestSupport.SafeRm

  # Each reply in these sessions waits 10 s (CodexRPC, ClaudeHost), and one
  # Codex brings from OpenAI, its account or its models, 30 s.
  @reply_ms 10_000
  @network_ms 30_000
  @id "1a2b3c4d-0001-4e5f-8a9b-0c1d2e3f4a01"

  setup do
    home = SafeRm.make_tmp_dir!("code-session-limit")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    manager = start_supervised!({WorkerManager, name: nil})
    test = self()
    recorder = start_supervised!({Task, fn -> recorder(manager, test, 8) end})

    for {agent, line} <- [{"codex", "codex-cli 0.177.4"}, {"claude", "2.1.346 (Claude Code)"}] do
      file = Path.join(home, agent)

      # Claude Code lists no other process; every session exits at once.
      File.write!(
        file,
        "#!/bin/sh\nif [ \"$1\" = --version ]; then echo '#{line}'; exit 0; fi\n" <>
          "if [ \"$1\" = agents ]; then echo '[]'; exit 0; fi\nexit 3\n"
      )

      File.chmod!(file, 0o700)
    end

    opts = [
      worker: recorder,
      home: home,
      user: "owner",
      path: "/bin:/usr/bin",
      find_executable: fn name ->
        file = Path.join(home, name)
        if File.exists?(file), do: file
      end,
      codex_home: Path.join(home, "codex-state"),
      claude_config_dir: Path.join(home, "claude-state"),
      reference: %{key: :crypto.strong_rand_bytes(32), aad: "one-owner"}
    ]

    %{home: home, opts: opts}
  end

  # Stands between an opener and the real manager: each launch's spec goes to
  # the test, and every request goes on as the caller sent it, so the manager
  # answers the caller itself. It hands on at most `left` requests.
  defp recorder(_manager, _test, 0), do: :ok

  defp recorder(manager, test, left) do
    receive do
      {:"$gen_call", _from, request} = call ->
        with {:launch, spec, _lease} <- request, do: send(test, {:launched, spec})
        send(manager, call)
        recorder(manager, test, left - 1)
    end
  end

  defp launched(vendor) do
    assert_receive {:launched, %{mode: "account", vendor: ^vendor} = spec}
    spec
  end

  defp assert_covers(spec, budget, replies, network \\ 0) do
    assert spec.timeout_ms == budget
    assert budget > replies * @reply_ms + network * @network_ms
  end

  test "a session's limit is its replies at their wait, then the close" do
    assert CodexRPC.session_ms(1) == 25_000
    assert CodexRPC.session_ms(9) == 105_000
    assert CodexRPC.session_ms(0, 1) == 45_000
    assert CodexRPC.session_ms(4, 5) == 205_000

    for bad <- [0, -1, 1.5, nil] do
      assert_raise FunctionClauseError, fn -> CodexRPC.session_ms(bad) end
    end

    assert_raise FunctionClauseError, fn -> CodexRPC.session_ms(1, -1) end
  end

  test "a Codex session opens only with the limit its opener states", ctx do
    assert_raise KeyError, fn -> CodexRPC.open(Path.join(ctx.home, "codex"), ctx.opts) end
    refute_received {:launched, _}
  end

  # initialize, then account/read.
  test "the Codex check covers its account read", ctx do
    assert %{state: :unverified} = Host.check("codex", ctx.opts)
    assert_covers(launched("codex"), 45_000, 1, 1)
  end

  # A linked computer stops a request at the deadline its home gives it, so
  # one that may ask Codex (`Options.deadline_ms/0`) covers each wait of a
  # Send: the version (5 s), the account check's whole session, the settings
  # probe's with its models on one page, then all three again once a kept
  # session unloaded (30 s).
  test "a Send's deadline on a linked computer covers every wait before its launch", ctx do
    Host.check("codex", ctx.opts)
    account = launched("codex").timeout_ms
    probe = CodexRPC.session_ms(4, 1)
    assert Options.deadline_ms() > 2 * (5_000 + account + probe) + 30_000
  end

  # initialize, two config reads, up to five model pages, then the session
  # check's thread/list and thread/read.
  test "the Codex settings probe covers every page and the session check", ctx do
    task = %{agent: "codex", cli_version: "0.177.4", native_id: nil, cwd: ctx.home}
    assert {:error, :unverified_cli} = Provider.inspect_agent(task, ctx.opts)
    assert_covers(launched("codex"), 205_000, 5, 5)
  end

  # initialize, then get_settings.
  test "the Claude settings probe covers both its requests", ctx do
    task = %{agent: "claude", cli_version: "2.1.346", native_id: nil, cwd: ctx.home}
    assert {:error, :unverified_cli} = Provider.inspect_agent(task, ctx.opts)
    assert_covers(launched("claude"), 25_000, 2)
  end

  # initialize, then rename_session, in the session Claude Code resumes.
  test "a Claude rename covers both its requests", ctx do
    cwd = ctx.home
    path = Path.join([ctx.home, "claude-state", "projects", "home", @id <> ".jsonl"])
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      Jason.encode!(%{type: "user", sessionId: @id, uuid: "u1", cwd: cwd}) <> "\n"
    )

    task = %{agent: "claude", native_id: @id, cwd: cwd, source_path: path}
    assert {:error, :unverified_cli} = Rename.cli(task, "Pear count", ctx.opts)
    assert_covers(launched("claude"), 25_000, 2)
  end

  # A linked computer stops a request at the deadline its home gives it, so
  # a rename's (`Rename.deadline_ms/0`) covers each wait inside it: a kept
  # session's unload (5 s), Claude Code's agents list (10 s, and 2 s to
  # drain), the CLI's whole session, then its close (10 s).
  test "a rename's deadline on a linked computer covers every wait of its run", ctx do
    path = Path.join([ctx.home, "claude-state", "projects", "home", @id <> ".jsonl"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Jason.encode!(%{type: "user", sessionId: @id, cwd: ctx.home}) <> "\n")
    task = %{agent: "claude", native_id: @id, cwd: ctx.home, source_path: path}
    assert {:error, :unverified_cli} = Rename.cli(task, "Pear count", ctx.opts)
    session = launched("claude").timeout_ms
    assert Rename.deadline_ms() > 5_000 + 12_000 + session + 10_000
  end

  # initialize, then thread/name/set.
  test "a Codex rename covers its one call", ctx do
    task = %{agent: "codex", native_id: "session", cwd: ctx.home}
    assert {:error, :unverified_cli} = Rename.cli(task, "Pear count", ctx.opts)
    assert_covers(launched("codex"), 25_000, 2)
  end

  # initialize, then up to five thread/list pages (Discovery). The open fails
  # first, so no page reaches a store.
  test "a Codex source listing covers every page of its job", ctx do
    source = %{vendor: "codex", dir: Path.join(ctx.home, "codex-state")}
    assert {:error, :agent_unavailable} = Sources.scan(source, nil, ctx.opts)
    assert_covers(launched("codex"), 65_000, 6)
  end

  # initialize, then one thread/list for live rollouts and one for archived.
  test "a Codex rollout lookup covers a list per archive state", ctx do
    dir = Path.join(ctx.home, "codex-state")
    name = "rollout-2026-01-31T11-20-30-#{@id}.jsonl"
    live = Path.join([dir, "sessions/2026/01/31", name])
    archived = Path.join([dir, "archived_sessions", String.replace(name, "0001", "0002")])
    files = [{live, {1, 1, 1, 1}}, {archived, {2, 2, 2, 2}}]

    assert {:error, :agent_unavailable} =
             Sources.codex_changes(%{vendor: "codex", dir: dir}, files, ctx.opts)

    assert_covers(launched("codex"), 35_000, 3)
  end

  # initialize, thread/read, then up to three turn pages.
  test "a Codex history read covers its thread read and every page it seeks", ctx do
    task = %{task_id: "t", native_id: "session", agent: "codex", cwd: nil}
    assert {:error, _} = History.page(task, :phone, %{}, ctx.opts)
    assert_covers(launched("codex"), 55_000, 5)
  end

  # initialize, up to four helper pages, then up to three turn pages.
  test "a Codex helper's history read covers its lookup and every page it seeks", ctx do
    task = %{task_id: "t", native_id: "parent", agent: "codex", cwd: nil}
    helper = %{"subagent" => FermixCoding.Codex.helper_id("child-1")}
    assert {:error, _} = History.page(task, :desktop, helper, ctx.opts)
    assert_covers(launched("codex"), 85_000, 8)
  end
end
