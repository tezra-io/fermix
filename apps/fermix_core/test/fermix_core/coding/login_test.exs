defmodule FermixCore.Coding.LoginTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Executor
  alias FermixCore.Coding.Executor.Login
  alias FermixCore.Coding.Executor.WorkerManager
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
    assert {:error, :not_found} = Login.cancel(id, "other", ctx.opts)
    assert :ok = Login.cancel(id, "phone", ctx.opts)
    assert_receive {:coding_login, ^id, {:error, :cancelled}}, 15_000
    assert File.read!(Path.join(ctx.home, "cancelled")) == "ok\n"
  end

  @signed_in """
    echo '{"method":"account/login/completed","params":{"loginId":"private_vendor_id","success":true}}'
    IFS= read -r account
    case "$account" in *account/read*) ;; *) exit 8;; esac
    echo '{"id":4,"result":{"account":{"type":"chatgpt","email":"pat@example.test","workspaceName":"Example"},"userId":"user-1"}}'
    IFS= read -r unused
  """

  # Code follows whatever account the CLI is signed in to, so a finished
  # sign-in names the account for people and never for a selection.
  test "a finished device sign-in answers the account's label and no account id", ctx do
    vendor(ctx, @url, @signed_in)
    assert {:ok, id} = Login.begin("codex", "phone", ctx.opts)
    assert_receive {:coding_login, ^id, {:challenge, _}}, 15_000
    assert_receive {:coding_login, ^id, {:ok, info}}, 15_000
    assert %{ready: true, state: :ready, account_label: "Example"} = info
    refute Map.has_key?(info, :account_id)
  end

  test "a companion can fetch and cancel only its own private device challenge across request processes",
       ctx do
    vendor(ctx, @url, @cancel)
    active = :"coding_login_test_#{System.unique_integer([:positive])}"
    registry = :"coding_login_events_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, name: active, keys: :unique})
    start_supervised!({Registry, name: registry, keys: :duplicate})
    sessions = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

    opts = [
      active: active,
      registry: registry,
      sessions: sessions,
      vendor_opts: ctx.opts,
      device_login?: true
    ]

    s = %{
      actor: "a",
      device: "phone",
      home: "h",
      executor_id: "machine",
      owner: "main",
      opts: opts,
      binding_revision: 3
    }

    start = %{"type" => "coding_login_begin", "action_window" => "window1", "agent" => "codex"}

    assert {:ok, %{login_id: id}} =
             Task.await(Task.async(fn -> Executor.call(s, start) end), 15_000)

    read = %{"type" => "coding_login_status", "login_id" => id, "action_window" => "window1"}
    # Another device's or window's sign-in is not found from here: the
    # refusal is about that one handle, never this device's Code access.
    assert {:error, :not_found} = Executor.call(%{s | actor: "other"}, read)
    assert {:error, :not_found} = Executor.call(s, %{read | "action_window" => "other"})

    assert {:ok, %{state: :challenge, url: @url, code: "ABCD-1234"} = challenge} =
             Executor.call(s, read)

    refute inspect(challenge) =~ "private_vendor_id"
    cancel = %{read | "type" => "coding_login_cancel"}
    assert {:error, :not_found} = Executor.call(%{s | device: "other"}, cancel)
    assert {:ok, %{cancelled: true}} = Executor.call(s, cancel)
    assert {:error, :not_found} = Executor.call(s, read)
    assert {:error, :host_sign_in_required} = Executor.call(s, %{start | "agent" => "claude"})

    assert {:error, :host_sign_in_required} =
             Executor.call(%{s | opts: Keyword.put(opts, :device_login?, false)}, start)
  end

  test "an untrusted URL cannot reach a device", ctx do
    vendor(ctx, "https://auth.openai.com.invalid/codex/device", @cancel)
    assert {:ok, id} = Login.begin("codex", "phone", ctx.opts)
    assert_receive {:coding_login, ^id, {:error, :invalid_challenge}}, 15_000
    refute_received {:coding_login, ^id, {:challenge, _}}
  end

  test "host-only Claude and managed Codex never initiate a device login", ctx do
    assert {:error, :host_sign_in_required} = Login.begin("claude", "phone", ctx.opts)

    assert {:error, :not_permitted} =
             Login.begin("codex", "phone", [deployment: :managed] ++ ctx.opts)
  end
end
