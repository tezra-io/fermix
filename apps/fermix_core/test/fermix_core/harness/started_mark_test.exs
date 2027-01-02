defmodule FermixCore.Harness.StartedMarkTest do
  @moduledoc """
  Every short launch of a coding CLI (version, sign-in, settings, rename,
  recap copy, list of sessions) tells the CLI that Fermix started it. Each
  one runs through the real worker, and the mark is read from the CLI's own
  process. A turn, a one-shot run and a command preset are held
  to the same beside their own tests: `Coding.ExecutionTest`, `RunTest`
  and `CommandToolTest`.
  """
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.ClaudeHost
  alias FermixCore.Coding.Executor.CodexReader
  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Executor.Login
  alias FermixCore.Coding.Executor.Provider
  alias FermixCore.Coding.Executor.Recap
  alias FermixCore.Coding.Executor.Rename
  alias FermixCore.Coding.Executor.Sources
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Harness.Env
  alias FermixCore.Harness.Vendors
  alias FermixTestSupport.CodexReaders
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.LaunchRecord
  alias FermixTestSupport.SafeRm

  @claude "5a1d2c3b-4e5f-4a6b-8c9d-0e1f2a3b4c5d"
  @codex "019b2c3d-4e5f-7a6b-8c9d-0e1f2a3b4c5d"
  @app_server "app-server --listen stdio://"
  # What makes Claude Code keep the files it changes, and give them back.
  @keeps "CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING"

  # Every control request is answered the same way, with what each reader needs.
  @claude_cli ~S"""
  #!/bin/sh
  set -eu
  case "$*" in
    --version) echo '2.1.358 (Claude Code)'; exit 0 ;;
    'auth status --json') echo '{"loggedIn":true,"authMethod":"api_key"}'; exit 0 ;;
    'agents --json --all') echo '[]'; exit 0 ;;
  esac
  while IFS= read -r line; do
    id=$(printf '%s' "$line" | sed -E 's/.*"request_id":"([^"]+)".*/\1/')
    printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":%s}}\n' "$id" \
      '{"current_permission_mode":"default","models":[],"applied":{},"effective":{},"response":"Pears.","synthetic":false,"session":{"model_usage":{}}}'
  done
  """

  @codex_cli ~S"""
  #!/bin/sh
  set -eu
  if [ "$1" = --version ]; then echo 'codex-cli 0.179.0'; exit 0; fi
  while IFS= read -r line; do
    id=$(printf '%s\n' "$line" | sed -n 's/^.*"id":\([0-9][0-9]*\).*$/\1/p')
    result='{}'
    case "$line" in
      *'"method":"initialized"'*) continue ;;
      *'"method":"account/read"'*) result='{"account":{"type":"apiKey"}}' ;;
      *'"method":"config/read"'*) result='{"config":{"model":"small-model"}}' ;;
      *'"method":"configRequirements/read"'*) result='{"requirements":null}' ;;
      *'"method":"model/list"'*) result='{"data":[],"nextCursor":null}' ;;
      *'"method":"thread/list"'*) result='{"data":[],"nextCursor":null}' ;;
      *'"method":"skills/list"'*) result='{"data":[{"cwd":"/","errors":[],"skills":[]}]}' ;;
    esac
    printf '{"id":%s,"result":%s}\n' "$id" "$result"
  done
  """

  # One worker for the file, as an engine has one.
  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup %{worker: worker} do
    home = SafeRm.make_tmp_dir!("started-mark")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    log = Path.join(home, "launches")

    for {name, script} <- [{"claude", @claude_cli}, {"codex", @codex_cli}] do
      file = Path.join(home, name)
      File.write!(file, script)
      File.chmod!(file, 0o700)
      LaunchRecord.install!(file, log)
    end

    opts = [
      worker: worker,
      home: home,
      user: "owner",
      path: "/bin:/usr/bin",
      claude_config_dir: Path.join(home, "claude-state"),
      codex_home: Path.join(home, "codex-state"),
      find_executable: &Path.join(home, &1)
    ]

    ctx = %{home: home, log: log, opts: opts}
    Map.merge(ctx, %{claude: Path.join(home, "claude"), codex: Path.join(home, "codex")})
  end

  # What was started since the test began, each of it marked by the name and
  # value the hook script of a terminal's plugin reads. Only what is asked of
  # files is told to keep them: none of these runs a turn that changes any.
  defp started(ctx, files \\ nil) do
    launches = LaunchRecord.launches(ctx.log)
    for launch <- launches, do: assert(launch.env["FERMIX_STARTED_CLI"] == "1", launch.args)
    for launch <- launches, do: assert(launch.env[@keeps] == files, launch.args)
    Enum.map(launches, & &1.args)
  end

  defp task(ctx, agent) do
    id = if agent == "claude", do: @claude, else: @codex
    %{agent: agent, native_id: id, cwd: ctx.home, cli_version: "1.0.0"}
  end

  test "the mark is one definition, the name and value a script outside the engine reads" do
    assert Env.mark() == %{"FERMIX_STARTED_CLI" => "1"}
    assert Env.mark_name() == "FERMIX_STARTED_CLI"
  end

  test "a version check, from the engine's worker and from a doctor's own", ctx do
    for {vendor, exe} <- [{"claude", ctx.claude}, {"codex", ctx.codex}],
        worker <- [[], [supervised: false]] do
      assert {:ok, _line} = Vendors.probe_version(vendor, exe, worker ++ ctx.opts)
    end

    assert started(ctx) == List.duplicate("--version", 4)
  end

  test "a sign-in check", ctx do
    assert %{ready: true} = Host.check("claude", ctx.opts)
    assert %{ready: true} = Host.check("codex", ctx.opts)
    assert started(ctx) == ["--version", "--version", @app_server, "auth status --json"]
  end

  test "a Codex sign-in", ctx do
    tasks = start_supervised!(Task.Supervisor)
    login = start_supervised!({Login, name: nil, task_supervisor: tasks})
    assert {:ok, id} = Login.begin("codex", "phone", [server: login] ++ ctx.opts)
    # The stand-in offers no device code, so the sign-in ends by itself.
    assert_receive {:coding_login, ^id, {:error, _}}, 15_000
    assert started(ctx) == [@app_server]
  end

  test "a read of the settings and models a session would run with", ctx do
    assert {:ok, _} = Provider.inspect_agent(task(ctx, "claude"), ctx.opts)
    assert {:ok, _} = Provider.inspect_agent(task(ctx, "codex"), ctx.opts)
    assert ["-p " <> _, @app_server] = started(ctx)
  end

  test "a rename of a session, and the list of running ones it reads first", ctx do
    transcript = Path.join([ctx.home, "claude-state", "projects", "work", @claude <> ".jsonl"])
    File.mkdir_p!(Path.dirname(transcript))
    row = %{type: "user", uuid: "u1", sessionId: @claude, cwd: ctx.home}
    File.write!(transcript, Jason.encode!(Map.put(row, :message, %{content: "asked"})) <> "\n")

    assert :ok = Rename.cli(task(ctx, "claude"), "Pears", ctx.opts)
    assert :ok = Rename.cli(task(ctx, "codex"), "Pears", ctx.opts)
    assert ["-p " <> resumed, "agents --json --all", @app_server] = started(ctx)
    assert resumed =~ "--resume #{@claude}"
  end

  # The stand-in has no files to name, so what is asked here is only how it was started.
  test "a look at the files a session would give back", ctx do
    message = "9b1c0c52-5a0e-4f53-9f0a-7d1f0a6f2c11"
    session = task(ctx, "claude")

    assert {:error, {"rewind_files", _}} =
             ClaudeHost.rewind_files(session, ctx.claude, message, ctx.opts)

    assert ["-p " <> looked] = started(ctx, "1")
    assert looked =~ "--resume #{@claude} --no-session-persistence --strict-mcp-config"
  end

  test "what is left of a plan", ctx do
    assert {:ok, _} = ClaudeHost.usage(ctx.claude, ctx.opts)
    assert ["-p " <> asked] = started(ctx)
    refute asked =~ "--resume"
  end

  test "a list of a harness's sessions", ctx do
    assert {:ok, []} = ClaudeHost.agents(ctx.claude, ctx.opts)
    source = %{vendor: "codex", home: "h", owner: "owner", executor_id: "e", account_id: "a"}
    source = Map.merge(source, %{generation: "g", dir: ctx.home})
    _ = Sources.scan(source, CodingStore.start!(), ctx.opts)
    assert started(ctx) == ["agents --json --all", @app_server]
  end

  test "the app-server that stays up to read Codex threads", ctx do
    opts = Keyword.merge(ctx.opts, CodexReaders.start!())
    assert {:ok, _} = CodexReader.call(ctx.codex, "thread/list", %{}, opts)
    assert started(ctx) == [@app_server]
  end

  # Neither stand-in gives a recap worth keeping; what is asked here is only
  # how the copy was started.
  test "the copy of a session that is asked for a recap", ctx do
    scope = %{store: CodingStore.start!(), home: "h", owner: "owner", executor_id: "e"}
    scope = Map.put(scope, :opts, registry: nil)
    base = %{task_id: "t", source_path: nil, root: ctx.home, model: "small-model"}
    base = Map.merge(base, %{holder: "idle", turn_at: 100, outcome: "completed"})
    base = Map.merge(base, %{attempts: 1, quiet_s: 300, last: nil})

    for agent <- ["claude", "codex"],
        do: _ = Recap.ask(scope, Map.merge(base, task(ctx, agent)), ctx.opts)

    assert ["-p " <> copy, @app_server] = started(ctx)
    assert copy =~ "--fork-session --no-session-persistence"
  end
end
