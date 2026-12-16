defmodule FermixCore.Coding.LoginTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Login
  alias FermixCore.Coding.WorkerManager
  alias FermixTestSupport.SafeRm

  setup do
    home = SafeRm.make_tmp_dir!("device-login")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    manager = start_supervised!({WorkerManager, name: nil})
    tasks = start_supervised!(Task.Supervisor)
    login = start_supervised!({Login, name: nil, task_supervisor: tasks})
    binary = Path.join(home, "codex")

    opts = [
      worker: manager,
      home: home,
      user: "owner",
      path: "/bin:/usr/bin",
      codex_home: home,
      find_executable: fn _ -> binary end,
      server: login
    ]

    %{home: home, program: binary, opts: opts}
  end

  defp vendor(ctx, url, finish) do
    File.write!(ctx.program, """
    #!/bin/sh
    set -eu
    IFS= read -r init
    echo '{"id":1,"result":{}}'
    IFS= read -r done
    IFS= read -r start
    case "$start" in *account/login/start*) ;; *) exit 4;; esac
    case "$start" in *chatgptDeviceCode*) ;; *) exit 5;; esac
    echo '{"id":2,"result":{"type":"chatgptDeviceCode","loginId":"private_vendor_id","verificationUrl":"#{url}","userCode":"ABCD-1234"}}'
    #{finish}
    """)

    File.chmod!(ctx.program, 0o700)
  end

  @url "https://auth.openai.com/codex/device"
  @cancel """
    IFS= read -r cancel
    case "$cancel" in *account/login/cancel*) ;; *) exit 6;; esac
    case "$cancel" in *private_vendor_id*) echo ok > "$HOME/cancelled";; *) exit 7;; esac
    echo '{"id":3,"result":{"status":"canceled"}}'
    IFS= read -r unused
  """

  test "one private device challenge, owner-bound cancellation and no raw login id", ctx do
    vendor(ctx, @url, @cancel)
    assert {:ok, id} = Login.begin("codex", "phone", ctx.opts)
    assert_receive {:coding_login, ^id, {:challenge, challenge}}, 15_000
    assert %{url: @url, code: "ABCD-1234"} = challenge
    refute inspect(challenge) =~ "private_vendor_id"
    assert {:error, :login_pending} = Login.begin("codex", "other", ctx.opts)
    assert {:error, :not_authorized} = Login.cancel(id, "other", ctx.opts)
    assert :ok = Login.cancel(id, "phone", ctx.opts)
    assert_receive {:coding_login, ^id, {:error, :cancelled}}, 15_000
    assert File.read!(Path.join(ctx.home, "cancelled")) == "ok\n"
  end

  test "an untrusted URL cannot reach a device", ctx do
    vendor(ctx, "https://auth.openai.com.invalid/codex/device", @cancel)
    assert {:ok, id} = Login.begin("codex", "phone", ctx.opts)
    assert_receive {:coding_login, ^id, {:error, :invalid_challenge}}, 15_000
    refute_received {:coding_login, ^id, {:challenge, _}}
  end

  test "completion on a different account never unblocks existing tasks", ctx do
    vendor(ctx, @url, ~S"""
    echo '{"method":"account/login/completed","params":{"loginId":"private_vendor_id","success":true}}'
    IFS= read -r get
    echo '{"id":4,"result":{"userId":"different","account":{"type":"chatgpt","planType":"plus","email":"test@example.test"}}}'
    IFS= read -r next
    """)

    assert {:ok, id} = Login.begin("codex", "phone", [expected_account: "previous"] ++ ctx.opts)
    assert_receive {:coding_login, ^id, {:challenge, _}}, 15_000
    assert_receive {:coding_login, ^id, {:error, :account_changed}}, 15_000
  end

  test "host-only Claude and managed Codex never initiate a device login", ctx do
    assert {:error, :host_sign_in_required} = Login.begin("claude", "phone", ctx.opts)

    assert {:error, :not_permitted} =
             Login.begin("codex", "phone", [deployment: :managed] ++ ctx.opts)
  end
end
