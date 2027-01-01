defmodule FermixCore.Coding.CheckLogTest do
  # A captured log is global: another test's lines would land in it.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.Provider
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  setup do
    home = SafeRm.make_tmp_dir!("code-check-log")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    manager = start_supervised!({WorkerManager, name: nil})

    opts = [
      worker: manager,
      home: home,
      user: "owner",
      path: "/bin:/usr/bin",
      find_executable: fn name ->
        file = Path.join(home, name)
        if File.exists?(file), do: file
      end,
      codex_home: Path.join(home, "codex-state"),
      claude_config_dir: Path.join(home, "claude-state")
    ]

    %{home: home, opts: opts}
  end

  defp script(ctx, agent, body) do
    file = Path.join(ctx.home, agent)
    File.write!(file, "#!/bin/sh\n" <> body)
    File.chmod!(file, 0o700)
  end

  defp codex(ctx, app_server) do
    script(
      ctx,
      "codex",
      "if [ \"$1\" = --version ]; then echo 'codex-cli 0.177.4'; exit 0; fi\n" <> app_server
    )
  end

  test "a version past its time limit names the agent, the step, the reason and the time", ctx do
    script(ctx, "codex", "exec sleep 30\n")

    log =
      capture_log(fn ->
        assert %{state: :unverified} =
                 Host.check("codex", [version_timeout_ms: 200] ++ ctx.opts)
      end)

    assert log =~ ~r/check for codex failed at version: \{:timeout, 200\} after \d+ ms/
    assert log =~ "unverified"
  end

  test "an app-server that exits before it answers is named at its open", ctx do
    codex(ctx, "IFS= read -r _initialize\nexit 3\n")

    log =
      capture_log(fn -> assert %{state: :unverified} = Host.check("codex", ctx.opts) end)

    assert log =~ ~r/check for codex failed at open: :cli_exited after \d+ ms/
  end

  # The account read starts 2 s into the session. Its own reply limit, here
  # shortened from its 30 s, ends it inside the session's budget, so the log
  # says the CLI timed out.
  test "an account read that never answers stops at its own reply limit", ctx do
    codex(ctx, ~S"""
    IFS= read -r _initialize
    sleep 2
    echo '{"id":1,"result":{"userAgent":"codex-cli/0.177.4"}}'
    while IFS= read -r _line; do :; done
    """)

    opts = [network_ms: 200] ++ ctx.opts
    log = capture_log(fn -> assert %{state: :unverified} = Host.check("codex", opts) end)

    assert log =~ ~r/check for codex failed at account read: :rpc_timeout after \d+ ms/
  end

  test "an unreadable answer is named without the CLI's output", ctx do
    script(ctx, "claude", ~S"""
    if [ "$1" = --version ]; then echo '2.1.346 (Claude Code)'; exit 0; fi
    echo 'token=secret123 owner@example.test'
    """)

    log =
      capture_log(fn -> assert %{state: :unverified} = Host.check("claude", ctx.opts) end)

    assert log =~ ~r/check for claude failed at auth status: :unreadable_answer after \d+ ms/
    refute log =~ "secret123"
    refute log =~ "owner@"
  end

  # Its words are for the owner's row. The log names the step and the reason, as ever.
  test "a CLI that refuses to run is named without its words", ctx do
    script(ctx, "claude", "echo 'owner@example.test must update' >&2\nexit 1\n")

    log =
      capture_log(fn ->
        assert %{state: :unverified, vendor_message: "owner@example.test must update"} =
                 Host.check("claude", ctx.opts)
      end)

    assert log =~ ~r/check for claude failed at version: :unverified_cli after \d+ ms/
    refute log =~ "must update"
  end

  # A probe that failed proves nothing about the sign-in, so the sessions
  # stay as they are and stay watched for the next sign-in change.
  test "a known profile whose check fails at boot names the agent and what it read", ctx do
    store = CodingStore.start!()
    {:ok, executor} = MachineStore.operation(:executor_id, server: store)

    s = %{
      home: "home",
      owner: "main",
      executor_id: executor,
      vendor: "claude",
      account_id: "work",
      generation: "a"
    }

    assert {:ok, :active} = MachineStore.operation({:catalog, {:activate, s}}, server: store)
    test = self()

    log =
      capture_log(fn ->
        start_supervised!(
          {Index,
           name: nil,
           store: store,
           enabled?: fn -> true end,
           linked?: false,
           source_opts: [claude_config_dir: ctx.home],
           profile_mark: fn _ -> :initial end,
           check: fn "claude", _ -> %{vendor: "claude", ready: false, state: :unverified} end,
           watch: fn _ ->
             send(test, :watching)
             {:ok, []}
           end,
           report: fn _, result -> send(test, {:reported, result}) end,
           scan: fn _, _, _ -> {:ok, %{changed: 0}} end}
        )

        assert_receive {:reported, {:error, :unverified}}
        assert_receive :watching
      end)

    assert log =~ ~r/could not confirm the claude sign-in \(:unverified\)/
    assert log =~ "its sessions answered {:ok, :unchanged}"
  end

  test "session files that cannot be watched are named with the cause, a CLI with none yet is not",
       ctx do
    refused = unwatched_log(ctx, {:listener, "Erlang error: :eacces"})
    assert refused =~ "Code cannot watch claude session files: {:listener, "
    assert refused =~ ":eacces"
    refute unwatched_log(ctx, :no_session_directory) =~ "cannot watch"
  end

  # What the observer logs when the listener's first start answers `reason`.
  defp unwatched_log(ctx, reason) do
    store = CodingStore.start!()
    {:ok, executor} = MachineStore.operation(:executor_id, server: store)
    test = self()
    s = %{home: "home", owner: "main", executor_id: executor, vendor: "claude"}

    index =
      start_supervised!(
        {Index,
         name: nil,
         store: store,
         enabled?: fn -> true end,
         linked?: false,
         source_opts: [claude_config_dir: ctx.home],
         profile_mark: fn _ -> :initial end,
         watch: fn _ -> {:error, reason} end,
         report: fn _, result -> send(test, {:reported, reason, result}) end,
         scan: fn _, _, _ -> {:ok, %{changed: 0}} end},
        id: {:index, reason}
      )

    source = Map.merge(s, %{account_id: "work", generation: "a"})

    capture_log(fn ->
      assert :ok = Index.activate(source, index)
      assert_receive {:reported, ^reason, {:ok, _}}, 10_000
    end)
  end

  # The settings probe behind every options read and Send says the same: the
  # agent, the step, the reason and the time, once, and a fault of the CLI's
  # reads as the CLI's, never as the worker's.
  defp facts(ctx), do: %{agent: "codex", cli_version: "0.177.4", native_id: nil, cwd: ctx.home}

  test "a settings probe whose app-server exits before it answers is named at its open", ctx do
    codex(ctx, "IFS= read -r _initialize\nexit 3\n")

    log =
      capture_log(fn ->
        assert {:error, :unverified_cli} = Provider.inspect_agent(facts(ctx), ctx.opts)
      end)

    assert log =~
             ~r/facts for codex failed at open: :cli_exited after \d+ ms, so it reads unverified_cli/
  end

  test "a settings read the app-server refuses is named at its step", ctx do
    codex(ctx, ~S"""
    IFS= read -r _initialize
    echo '{"id":1,"result":{"userAgent":"codex-cli/0.177.4"}}'
    IFS= read -r _initialized
    IFS= read -r _config
    echo '{"id":2,"error":{"code":-32600,"message":"private detail"}}'
    while IFS= read -r _line; do :; done
    """)

    log =
      capture_log(fn ->
        assert {:error, :unverified_cli} = Provider.inspect_agent(facts(ctx), ctx.opts)
      end)

    assert log =~ ~r/facts for codex failed at config read: :rpc_rejected after \d+ ms/
    refute log =~ "private detail"
  end

  test "a settings probe on a worker that is gone keeps the worker's word, and says so", ctx do
    codex(ctx, "exit 0\n")
    gone = start_supervised!({WorkerManager, name: nil}, id: :gone)
    :ok = stop_supervised(:gone)
    opts = Keyword.put(ctx.opts, :worker, gone)

    log =
      capture_log(fn ->
        assert {:error, :worker_unavailable} = Provider.inspect_agent(facts(ctx), opts)
      end)

    assert log =~
             ~r/facts for codex failed at open: :worker_unavailable after \d+ ms, so it reads worker_unavailable/
  end
end
