defmodule FermixCore.Coding.HostTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.CodexAccount
  alias FermixCore.Coding.Executor.CodexRPC
  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Executor.Probe
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixTestSupport.SafeRm

  setup do
    home = SafeRm.make_tmp_dir!("code-host")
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

  defp stub(ctx, agent, script) do
    file = Path.join(ctx.home, agent)
    version = if agent == "codex", do: "codex-cli 0.177.4", else: "2.1.346 (Claude Code)"

    File.write!(
      file,
      "#!/bin/sh\nset -eu\nif [ \"$1\" = --version ]; then echo '#{version}'; exit 0; fi\n" <>
        script
    )

    File.chmod!(file, 0o700)
  end

  test "warnings on stderr are never parsed as the installed version or a structured account",
       ctx do
    exe = Path.join(ctx.home, "claude")

    File.write!(exe, ~S"""
    #!/bin/sh
    set -eu
    echo 'WARNING: a config directory /fixture/private (9.9.9) was unavailable' >&2
    case "$*" in
      --version) echo '2.1.348 (Claude Code)';;
      'auth status --json') echo '{"loggedIn":true,"authMethod":"api_key"}';;
      *) exit 1;;
    esac
    """)

    File.chmod!(exe, 0o700)
    assert %{ready: true, billing: :api, version: "2.1.348"} = Host.check("claude", ctx.opts)
  end

  test "session bookkeeping cannot change the account fingerprint but a credential change can",
       ctx do
    root = ctx.opts[:claude_config_dir]
    File.mkdir_p!(root)

    mark = fn ->
      # The program is separate. Check only the profile fields of the mark.
      {_, credentials, settings} =
        Host.mark(%{vendor: "claude", dir: Path.join(root, "projects")})

      {credentials, settings}
    end

    before_change = mark.()
    File.write!(Path.join(root, ".claude.json"), ~s({"projects":{}}))
    File.write!(Path.join(ctx.home, ".claude.json"), ~s({"other":123}))
    assert before_change == mark.()
    File.write!(Path.join(root, ".credentials.json"), "not a credential")
    credentials = mark.()
    assert credentials != before_change
    File.write!(Path.join(root, "settings.json"), "{}")
    assert mark.() != credentials
    refute inspect(mark.()) =~ "not a credential"
  end

  test "a cached account change is distinct from expiry and blocked CLI access", ctx do
    stub(
      ctx,
      "claude",
      ~S|echo '{"loggedIn":true,"authMethod":"claude.ai","email":"owner@example.test","loginExpiresAt":"2023-01-01T00:00:00Z"}'
|
    )

    assert %{state: :expired, ready: false} =
             Host.check("claude", [now: 1_735_689_600] ++ ctx.opts)

    stub(
      ctx,
      "claude",
      ~S|echo '{"loggedIn":true,"authMethod":"claude.ai","email":"owner@example.test","loginExpiresAt":"2025-01-02T00:00:00Z"}'
|
    )

    assert %{state: :expiring, ready: true} =
             Host.check("claude", [now: 1_735_689_600] ++ ctx.opts)

    File.chmod!(Path.join(ctx.home, "claude"), 0o600)
    assert %{state: :forbidden, ready: false} = Host.check("claude", ctx.opts)
  end

  test "worker loss on a Codex check does not ask an owner to sign in again", ctx do
    stub(ctx, "codex", "exit 0\n")
    worker = ctx.opts[:worker]
    monitor = Process.monitor(worker)
    GenServer.stop(worker)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}

    assert %{state: :worker_unavailable, ready: false, recovery: nil} =
             Host.check("codex", ctx.opts)
  end

  test "a missing CLI and a login file alone are never reported ready", ctx do
    assert %{state: :missing, ready: false} = Host.check("claude", ctx.opts)
    stub(ctx, "claude", "exit 1\n")
    assert %{state: :unverified, ready: false} = Host.check("claude", ctx.opts)
    stub(ctx, "claude", ~S|echo '{"loggedIn":false,"authMethod":"none"}'
exit 1
|)
    assert %{state: :signed_out, ready: false, recovery: :host} = Host.check("claude", ctx.opts)
  end

  test "Claude native evidence keeps method and binding without a login cache or prompt", ctx do
    stub(ctx, "claude", ~S"""
    [ "$*" = "auth status --json" ]
    [ "$USER" = "owner" ] && [ "$CLAUDE_CONFIG_DIR" = "$HOME/claude-state" ]
    echo '{"loggedIn":true,"authMethod":"claude.ai","email":"owner@example.test","orgId":"team","accessToken":"secret123","configDirectory":"private_dir"}'
    """)

    info = Host.check("claude", ctx.opts)

    assert %{ready: true, billing: :subscription, state: :ready, account_id: id, recovery: :host} =
             info

    assert is_binary(id)
    assert info.version == "2.1.346"
    assert info.account_label == "o…@example.test"
    refute inspect(info) =~ "owner@example.test"
    refute inspect(info) =~ "secret123"
    refute inspect(info) =~ "private_dir"

    assert %{account_id: ^id} = Host.check("claude", ctx.opts)
  end

  test "a Codex update reaches its own account probe", ctx do
    file = Path.join(ctx.home, "codex")

    File.write!(file, ~S"""
    #!/bin/sh
    if [ "$1" = --version ]; then echo 'codex-cli 0.178.0'; exit 0; fi
    IFS= read -r _init
    echo '{"id":1,"result":{"userAgent":"fermix/0.178.0"}}'
    IFS= read -r _ready
    IFS= read -r _query
    echo '{"id":2,"result":{"account":null}}'
    IFS= read -r _close
    """)

    File.chmod!(file, 0o700)
    assert %{state: :signed_out, version: "0.178.0"} = Host.check("codex", ctx.opts)
  end

  test "any installed release is checked, and a passive check never starts it", ctx do
    exe = Path.join(ctx.home, "codex")

    File.write!(exe, ~S"""
    #!/bin/sh
    if [ "$1" = --version ]; then
      echo 'codex-cli 9.0.1'
      echo 'secret profile data'
      echo 'probed' >> "$HOME/log"
      exit 0
    fi
    IFS= read -r _init
    echo '{"id":1,"result":{"userAgent":"fermix/9.0.1"}}'
    IFS= read -r _ready
    IFS= read -r _query
    echo '{"id":2,"result":{"account":null}}'
    IFS= read -r _close
    """)

    File.chmod!(exe, 0o700)
    assert %{ready: false} = Host.passive("codex", ctx.opts)
    refute File.exists?(Path.join(ctx.home, "log"))

    assert %{ready: false, version: "9.0.1", state: :signed_out} =
             view =
             Host.check("codex", ctx.opts)

    refute inspect(view) =~ "secret"
    assert File.read!(Path.join(ctx.home, "log")) == "probed\n"
  end

  test "a non-label never reaches the display as an account identity" do
    account = %{
      "type" => "chatgpt",
      "workspaceName" => "\\u0000/private/profile",
      "email" => "owner@example.test"
    }

    assert %{account_label: "o…@example.test"} =
             view =
             Host.record("codex", CodexAccount.said({:ok, %{"account" => account}, %{}}),
               home: "/fixture",
               codex_home: "/fixture/store"
             )

    refute inspect(view) =~ "/private"
    refute inspect(view) =~ "owner@"
  end

  test "Codex uses a scoped app-server read, no dummy turn, no personal token", ctx do
    stub(ctx, "codex", ~S"""
    [ "$1" = app-server ] && [ "$CODEX_HOME" = "$HOME/codex-state" ]
    IFS= read -r initialize
    echo '{"id":1,"result":{"userAgent":"codex-cli/0.177.4"}}'
    IFS= read -r initialized
    IFS= read -r query
    case "$query" in *account/read*) ;; *) exit 1;; esac
    echo '{"id":2,"result":{"userId":"user-a","account":{"type":"chatgpt","planType":"plus","email":"codex@example.test","workspaceName":"Example"}}}'
    IFS= read -r next
    """)

    assert %{
             ready: true,
             billing: :subscription,
             account_id: id,
             recovery: :device_code,
             version: "0.177.4",
             account_label: "Example"
           } = Host.check("codex", ctx.opts)

    assert %{active: 0} = WorkerManager.status(ctx.opts[:worker])
    refute_received {:command_host_exit, _, _}
    refute id =~ "user-a"

    assert %{state: :not_permitted, ready: false} =
             Host.check("codex", [deployment: :managed] ++ ctx.opts)
  end

  test "a CLI whose version outlives its time limit reads unverified, not a worker failure",
       ctx do
    for agent <- ~w(codex claude) do
      file = Path.join(ctx.home, agent)
      File.write!(file, "#!/bin/sh\nif [ \"$1\" = --version ]; then exec sleep 30; fi\nexit 1\n")
      File.chmod!(file, 0o700)

      assert %{state: :unverified, ready: false, recovery: nil} =
               Host.check(agent, [version_timeout_ms: 200] ++ ctx.opts)
    end
  end

  # Each question starts the program and ends only once the other has started
  # it too, so asked one after the other neither would.
  test "the version and the account are asked for at once", ctx do
    meet = ~S"""
    #!/bin/sh
    meet() {
      : > "$HOME/$1"
      n=0
      while [ ! -e "$HOME/$2" ] && [ "$n" -lt 600 ]; do sleep 0.05; n=$((n + 1)); done
      [ -e "$HOME/$2" ]
    }
    """

    codex = ~S"""
    if [ "$1" = --version ]; then meet codex-v codex-a && echo 'codex-cli 0.177.4'; exit; fi
    meet codex-a codex-v || exit 1
    IFS= read -r _init
    echo '{"id":1,"result":{"userAgent":"codex-cli/0.177.4"}}'
    IFS= read -r _ready
    IFS= read -r _query
    echo '{"id":2,"result":{"account":null}}'
    IFS= read -r _close
    """

    claude = ~S"""
    if [ "$1" = --version ]; then meet claude-v claude-a && echo '2.1.346 (Claude Code)'; exit; fi
    meet claude-a claude-v || exit 1
    echo '{"loggedIn":true,"authMethod":"api_key"}'
    """

    for {agent, script, version, state} <- [
          {"codex", codex, "0.177.4", :signed_out},
          {"claude", claude, "2.1.346", :ready}
        ] do
      exe = Path.join(ctx.home, agent)
      File.write!(exe, meet <> script)
      File.chmod!(exe, 0o700)
      opts = [version_timeout_ms: 40_000] ++ ctx.opts
      assert %{version: ^version, state: ^state} = Host.check(agent, opts)
    end
  end

  test "a version already known starts the CLI for the account alone", ctx do
    exe = Path.join(ctx.home, "claude")

    File.write!(exe, ~S"""
    #!/bin/sh
    echo "$*" >> "$HOME/log"
    echo '{"loggedIn":true,"authMethod":"api_key"}'
    """)

    File.chmod!(exe, 0o700)
    known = [version: "2.1.346"] ++ ctx.opts
    assert %{ready: true, version: "2.1.346"} = Host.check("claude", known)
    assert File.read!(Path.join(ctx.home, "log")) == "auth status --json
"

    # A failed account check still names the program it asked.
    File.write!(exe, "#!/bin/sh
exit 1
")
    assert %{state: :unverified, version: "2.1.346"} = Host.check("claude", known)
  end

  # The second app-server exits before Fermix writes to it or after: either
  # way the CLI ended, and the worker that reported it is sound.
  test "an app-server that exits before it answers initialize reads unverified", ctx do
    for script <- ["IFS= read -r _initialize\nexit 3\n", "exit 0\n"] do
      stub(ctx, "codex", script)

      assert %{state: :unverified, ready: false, recovery: nil} =
               Host.check("codex", ctx.opts)
    end
  end

  # A CLI that wants an update refuses to run and says so. The owner reads its own words on
  # the row, with its keys hidden and the cut of a failed turn's.
  describe "a CLI that ends with an error in a check" do
    @key "sk-ant-api03-" <> String.duplicate("q", 40)
    @wants "It needs an update. A newer version (9.9.9 or higher) is required to continue."

    defp program(ctx, agent, script) do
      file = Path.join(ctx.home, agent)
      File.write!(file, "#!/bin/sh\n" <> script)
      File.chmod!(file, 0o700)
    end

    test "at its version gives its last words to the row, whichever harness it is", ctx do
      for {agent, name} <- [{"codex", "codex"}, {"claude", "claude"}, {"antigravity", "agy"}] do
        program(ctx, name, """
        echo 'Starting'
        printf '%s\\n' '#{@wants}' '' 'To update, run it (#{@key})' >&2
        exit 1
        """)

        assert %{state: :unverified, vendor_message: said} = view = Host.check(agent, ctx.opts)
        assert said =~ ~r/\AStarting #{Regex.escape(@wants)} To update, run it \(\S+\)\z/
        refute said =~ @key
        refute Map.has_key?(view, :version)
      end
    end

    test "at its account gives them beside the version it has", ctx do
      stub(ctx, "claude", "echo '#{@wants}' >&2; exit 1\n")

      assert %{state: :unverified, version: "2.1.346", vendor_message: @wants} =
               Host.check("claude", ctx.opts)

      # Codex answers its account from a server of its own, which has not answered yet. What
      # it wrote on the way is no part of its words.
      for script <- ["echo '#{@wants}' >&2; exit 3\n", "echo '#{@wants}' >&2; exit 0\n"] do
        stub(ctx, "codex", script)

        assert %{state: :unverified, version: "0.177.4", vendor_message: @wants} =
                 Host.check("codex", ctx.opts)
      end
    end

    test "keeps the end of what it wrote, at most 500 bytes of it", ctx do
      program(ctx, "claude", "printf 'more %.0s' $(seq 300) >&2; echo 'and why.' >&2; exit 1\n")
      assert %{vendor_message: said} = Host.check("claude", ctx.opts)
      assert byte_size(said) <= 500 and byte_size(said) > 400
      assert String.ends_with?(said, "more and why.")
    end

    # Such an answer can hold the name of the account.
    test "gives no words where it ended well, though its answer was not read", ctx do
      odd = "echo 'gardener@example.test is here'; echo 'gardener@example.test' >&2; exit 0\n"

      for {agent, name} <- [{"codex", "codex"}, {"claude", "claude"}, {"antigravity", "agy"}] do
        program(ctx, name, odd)
        view = Host.check(agent, ctx.opts)
        assert view.state == :unverified
        refute inspect(view) =~ "gardener"
      end

      stub(ctx, "claude", odd)
      view = Host.check("claude", ctx.opts)
      assert %{state: :unverified, version: "2.1.346"} = view
      refute inspect(view) =~ "gardener"
    end

    # Its status command says with 1 that nobody is signed in, whatever it wrote.
    test "Antigravity's signed-out answer stays that", ctx do
      program(ctx, "agy", """
      if [ "$1" = --version ]; then echo 'agy 9.9.9'; exit 0; fi
      echo 'Error: not signed in' >&2
      exit 1
      """)

      view = Host.check("antigravity", ctx.opts)
      assert %{state: :signed_out, version: "9.9.9"} = view
      refute Map.has_key?(view, :vendor_message)
    end
  end

  # It is stopped at its reply limit, here shortened from its 10 s.
  test "an app-server that never answers reads unverified", ctx do
    stub(ctx, "codex", "while IFS= read -r _line; do :; done\n")
    opts = [reply_ms: 200] ++ ctx.opts
    assert %{state: :unverified, ready: false, recovery: nil} = Host.check("codex", opts)
  end

  # Codex brings its account and its models from OpenAI, which was measured
  # past ten seconds: their replies have a wait of their own, longer than a
  # local one's, which this test shortens once the session is open.
  test "an account or a model list that takes longer than a local reply still answers", ctx do
    stub(ctx, "codex", ~S"""
    IFS= read -r _initialize
    echo '{"id":1,"result":{"userAgent":"codex-cli/0.177.4"}}'
    IFS= read -r _initialized
    IFS= read -r _query
    sleep 1
    echo '{"id":2,"result":{"slow":true}}'
    IFS= read -r _close
    """)

    exe = Path.join(ctx.home, "codex")
    opts = Keyword.put(ctx.opts, :timeout_ms, CodexRPC.session_ms(0, 1))

    ask = fn method ->
      assert {:ok, conn} = CodexRPC.open(exe, opts)
      answer = CodexRPC.call(%{conn | reply_ms: 100}, 2, method, %{})
      assert :ok = CodexRPC.close(conn)
      answer
    end

    asked = for method <- ~w(account/read model/list), do: Task.async(fn -> ask.(method) end)
    assert [{:ok, slow, _}, {:ok, slow, _}] = Task.await_many(asked, 45_000)
    assert slow == %{"slow" => true}
  end

  test "a worker lost during the app-server exchange still reads worker_unavailable", ctx do
    stub(ctx, "codex", "while IFS= read -r _line; do :; done\n")
    manager = ctx.opts[:worker]

    check =
      Task.async(fn ->
        receive do
          :go -> Host.check("codex", ctx.opts)
        end
      end)

    # The manager is a sensitive process, so the check's own sends are traced.
    session = :trace.session_create(:host_check_worker_lost, self(), [])
    on_exit(fn -> :trace.session_destroy(session) end)
    1 = :trace.process(session, check.pid, true, [:send])
    send(check.pid, :go)

    # A check's first write is its initialize request, after the worker booted twice.
    assert_receive {:trace, _, :send, {:"$gen_call", _, {:input, _, _}}, ^manager}, 30_000
    %{port: port} = :sys.get_state(manager)
    send(manager, {port, {:data, "invalid envelope"}})

    assert %{state: :worker_unavailable, ready: false, recovery: nil} =
             Task.await(check, 30_000)
  end

  # Each reader of a CLI writes through this, and one can end between two of its writes.
  test "an operation that ended under a write is read from the exit it delivered" do
    ref = make_ref()
    conn = %{stream: %{ref: ref, host: start_supervised!({Task, &refuse/0})}}
    write = fn -> Probe.write(conn, "{}\n") end

    send(self(), {:command_host_exit, ref, {:ok, %{exit: 2, truncated?: false}}})
    assert {:error, :cli_exited} = write.()
    send(self(), {:command_host_exit, ref, {:error, :worker_lost}})
    assert {:error, :worker_lost} = write.()
    send(self(), {:command_host_exit, ref, {:error, {:subscriber_stalled, 2_100_000}}})
    assert {:error, :rpc_limit} = write.()
    assert {:error, :stale_operation} = write.()
  end

  # A manager whose operation has ended.
  defp refuse do
    receive do
      {:"$gen_call", from, {:input, _ref, "{}\n"}} ->
        GenServer.reply(from, {:error, :stale_operation})
        refuse()
    end
  end
end
