defmodule FermixCore.Coding.LoginTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Executor
  alias FermixCore.Coding.Executor.Challenge
  alias FermixCore.Coding.Executor.Login
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixTestSupport.CodingDriver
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

  # A paired phone's scope on this computer, and its request to sign in to
  # Codex from one action window.
  defp phone(ctx) do
    active = :"coding_login_test_#{System.unique_integer([:positive])}"
    registry = :"coding_login_events_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, name: active, keys: :unique})
    start_supervised!({Registry, name: registry, keys: :duplicate})
    sessions = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    opts = [active: active, registry: registry, sessions: sessions, vendor_opts: ctx.opts]

    %{
      actor: "a",
      device: "phone",
      home: "h",
      executor_id: "machine",
      owner: "main",
      opts: opts,
      binding_revision: 3
    }
  end

  defp begin(window),
    do: %{"type" => "coding_login_begin", "action_window" => window, "agent" => "codex"}

  defp read(id, window),
    do: %{"type" => "coding_login_status", "login_id" => id, "action_window" => window}

  # Each request of an app is a process of its own.
  defp ask(s, req), do: Task.await(Task.async(fn -> Executor.call(s, req) end), 15_000)

  test "a companion can fetch and cancel only its own private device challenge across request processes",
       ctx do
    vendor(ctx, @url, @cancel)
    s = phone(ctx)
    assert {:ok, %{login_id: id}} = ask(s, begin("window1"))
    read = read(id, "window1")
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
    claude = %{begin("window1") | "agent" => "claude"}
    assert {:error, :host_sign_in_required} = Executor.call(s, claude)

    managed = Keyword.put(s.opts, :vendor_opts, [deployment: :managed] ++ ctx.opts)

    assert {:error, :host_sign_in_required} =
             Executor.call(%{s | opts: managed}, begin("window1"))
  end

  # The owner leaves the app for the vendor's page, which can end the app's
  # connection and its action window while the code still waits.
  test "a device that comes back in a new window takes its own waiting sign-in up again", ctx do
    vendor(ctx, @url, @cancel)
    s = phone(ctx)
    assert {:ok, %{login_id: id, revision: 1}} = ask(s, begin("window1"))
    assert {:ok, %{expires_in_s: whole}} = ask(s, read(id, "window1"))
    assert whole in 590..600
    assert {:error, :login_pending} = ask(%{s | device: "other"}, begin("window1"))

    [{pid, _}] = Registry.lookup(s.opts[:active], {:login, id})
    :sys.replace_state(pid, &%{&1 | until: &1.until - 400_000})
    assert {:ok, %{login_id: ^id, revision: 1}} = ask(s, begin("window2"))
    assert {:error, :not_found} = ask(s, read(id, "window1"))
    assert {:ok, %{code: "ABCD-1234", expires_in_s: left}} = ask(s, read(id, "window2"))
    assert left in 190..200
    cancel = %{read(id, "window2") | "type" => "coding_login_cancel"}
    assert {:ok, %{cancelled: true}} = ask(s, cancel)
  end

  # Codex reads the account last, and takes the cancel in place of its answer.
  test "a cancel that arrives as the owner's sign-in is finished says it is over", ctx do
    {_out, 0} = System.cmd("mkfifo", [Path.join(ctx.home, "gate")])

    done =
      ~s(echo '{"method":"account/login/completed","params":{"loginId":"private_vendor_id","success":true}}')

    vendor(
      ctx,
      @url,
      "#{done}\nIFS= read -r account\nIFS= read -r go < \"$HOME/gate\"\nIFS= read -r unused"
    )

    s = phone(ctx)
    assert {:ok, %{login_id: id}} = ask(s, begin("window1"))
    opened = CodingDriver.open_gate(Path.join(ctx.home, "gate"))
    cancel = %{read(id, "window1") | "type" => "coding_login_cancel"}
    assert {:error, :not_found} = ask(s, cancel)
    :ok = File.close(opened)
  end

  # What the vendor answers once the owner has refused it on its page.
  @refused """
    IFS= read -r passed < "$HOME/gate"
    echo '{"method":"account/login/completed","params":{"loginId":"private_vendor_id","success":false}}'
  """

  test "a sign-in that failed makes way for the device's next one", ctx do
    {_out, 0} = System.cmd("mkfifo", [Path.join(ctx.home, "gate")])
    vendor(ctx, @url, @refused <> @cancel)
    s = phone(ctx)
    assert {:ok, %{login_id: id}} = ask(s, begin("window1"))
    [{pid, _}] = Registry.lookup(s.opts[:active], {:login, id})
    :ok = :sys.install(pid, {&seen/3, self()})
    opened = CodingDriver.open_gate(Path.join(ctx.home, "gate"))
    assert_receive {:seen, {:coding_login, _, {:error, :login_failed}}}, 15_000
    :ok = File.close(opened)
    assert {:error, :login_failed} = ask(s, read(id, "window1"))

    vendor(ctx, @url, @cancel)
    assert {:ok, %{login_id: next}} = ask(s, begin("window2"))
    assert next != id
    cancel = %{read(next, "window2") | "type" => "coding_login_cancel"}
    assert {:ok, %{cancelled: true}} = ask(s, cancel)
  end

  # The vendor's page says the sign-in is done, and only then does the owner
  # come back to the app.
  test "a sign-in finished while its app was away is told to the app that comes back", ctx do
    {_out, 0} = System.cmd("mkfifo", [Path.join(ctx.home, "gate")])
    vendor(ctx, @url, "IFS= read -r passed < \"$HOME/gate\"\n" <> @signed_in)
    s = phone(ctx)
    assert {:ok, %{login_id: id}} = ask(s, begin("window1"))
    [{pid, _}] = Registry.lookup(s.opts[:active], {:login, id})
    :ok = :sys.install(pid, {&seen/3, self()})
    opened = CodingDriver.open_gate(Path.join(ctx.home, "gate"))
    assert_receive {:seen, {:coding_login, _, {:ok, _}}}, 15_000
    :ok = File.close(opened)

    assert {:ok, %{login_id: ^id}} = ask(s, begin("window2"))
    assert {:ok, %{state: :ready, account_label: "Example"}} = ask(s, read(id, "window2"))

    # Told of it, the owner can sign in again, such as to another account.
    vendor(ctx, @url, @cancel)
    assert {:ok, %{login_id: next}} = ask(s, begin("window2"))
    assert next != id
  end

  test "a cancel is answered once the CLI let go, so a new sign-in is never refused", ctx do
    {_out, 0} = System.cmd("mkfifo", [Path.join(ctx.home, "gate")])

    slow =
      String.replace(
        @cancel,
        "echo '{\"id\":3",
        "IFS= read -r go < \"$HOME/gate\"; echo '{\"id\":3"
      )

    vendor(ctx, @url, slow)
    s = phone(ctx)
    assert {:ok, %{login_id: id}} = ask(s, begin("window1"))
    cancel = %{read(id, "window1") | "type" => "coding_login_cancel"}
    [{pid, _}] = Registry.lookup(s.opts[:active], {:login, id})
    :ok = :sys.install(pid, {&seen/3, self()})
    asked = Task.async(fn -> Executor.call(s, cancel) end)
    assert_receive {:seen, {:"$gen_call", _, {"coding_login_cancel", _}}}, 15_000
    assert {:error, :not_found} = ask(s, read(id, "window1"))
    assert {:error, :login_pending} = ask(s, begin("window1"))
    opened = CodingDriver.open_gate(Path.join(ctx.home, "gate"))
    assert {:ok, %{cancelled: true}} = Task.await(asked, 15_000)
    :ok = File.close(opened)
    assert {:ok, %{login_id: next}} = ask(s, begin("window1"))
    assert next != id
  end

  test "a CLI that gives no code in time leaves no sign-in behind", ctx do
    vendor(ctx, @url, @cancel)
    s = phone(ctx)
    opts = Keyword.put(s.opts, :login_wait_ms, 0)
    assert {:error, :login_failed} = ask(%{s | opts: opts}, begin("window1"))
    assert [] = DynamicSupervisor.which_children(s.opts[:sessions])
  end

  test "a CLI that ends while the code waits says the sign-in did not finish", ctx do
    {_out, 0} = System.cmd("mkfifo", [Path.join(ctx.home, "gate")])
    vendor(ctx, @url, "IFS= read -r passed < \"$HOME/gate\"")
    assert {:ok, id} = Login.begin("codex", "phone", ctx.opts)
    assert_receive {:coding_login, ^id, {:challenge, _}}, 15_000
    :ok = File.close(CodingDriver.open_gate(Path.join(ctx.home, "gate")))
    assert_receive {:coding_login, ^id, {:error, :login_failed}}, 15_000
  end

  defp seen(test, {:in, message}, _state), do: tap(test, &send(&1, {:seen, message}))
  defp seen(test, _event, _state), do: test

  test "a signed-out Codex offers the device sign-in with nothing set, and never on a managed service" do
    codex = %{vendor: "codex", recovery: :device_code}
    assert Challenge.surface(codex, []).recovery == :device_code
    assert Challenge.surface(codex, vendor_opts: [deployment: :managed]).recovery == :host
    assert Challenge.surface(%{vendor: "claude", recovery: :host}, []).recovery == :host
    assert Challenge.surface(%{vendor: "codex", recovery: :host}, []).recovery == :host
  end

  test "a CLI that refuses the sign-in says it is not offered there", ctx do
    vendor(ctx, @url, "")

    refusing =
      String.replace(
        File.read!(ctx.program),
        ~r/"result":\{"type".*\}\}/,
        ~s("error":{"code":1}})
      )

    File.write!(ctx.program, refusing <> "IFS= read -r unused\n")
    assert {:ok, id} = Login.begin("codex", "phone", ctx.opts)
    assert_receive {:coding_login, ^id, {:error, :login_unavailable}}, 15_000
  end

  test "no status or crash report of a waiting sign-in shows its code", ctx do
    vendor(ctx, @url, @cancel)
    s = phone(ctx)
    assert {:ok, %{login_id: id}} = ask(s, begin("window1"))
    [{pid, _}] = Registry.lookup(s.opts[:active], {:login, id})
    refute inspect(:sys.get_status(pid), limit: :infinity) =~ "ABCD-1234"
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
