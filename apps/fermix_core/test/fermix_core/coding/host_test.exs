defmodule FermixCore.Coding.HostTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Host
  alias FermixCore.Coding.WorkerManager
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
    File.write!(file, "#!/bin/sh\nset -eu\n" <> script)
    File.chmod!(file, 0o700)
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
    refute inspect(info) =~ "secret123"
    refute inspect(info) =~ "private_dir"

    assert %{state: :account_changed, ready: false} =
             Host.check("claude", [expected_account: "other"] ++ ctx.opts)

    assert %{account_id: ^id} = Host.check("claude", ctx.opts)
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

    assert %{ready: true, billing: :subscription, account_id: id, recovery: :device_code} =
             Host.check("codex", ctx.opts)

    assert %{active: 0, status: :stopped} = WorkerManager.status(ctx.opts[:worker])
    refute_received {:command_host_exit, _, _}
    refute id =~ "user-a"

    assert %{state: :not_permitted, ready: false} =
             Host.check("codex", [deployment: :managed] ++ ctx.opts)
  end
end
