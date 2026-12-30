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

    %{home: home, program: binary, opts: opts, tasks: tasks}
  end

  @url "https://auth.openai.com/codex/device"

  defp vendor(ctx, url, finish) do
    File.write!(ctx.program, """
    #!/bin/sh
    set -eu
    IFS= read -r init
    echo '{"id":1,"result":{}}'
    IFS= read -r done
    IFS= read -r start
    case "$start" in *account/login/start*) ;; *) exit 4;; esac
    case "$start" in *'"chatgptDeviceCode"'*) ;; *) exit 5;; esac
    echo '{"id":2,"result":{"type":"chatgptDeviceCode","loginId":"private_vendor_id","verificationUrl":"#{url}","userCode":"ABCD-1234"}}'
    #{finish}
    """)

    File.chmod!(ctx.program, 0o700)
  end

  @state "pear_state_0123456789_abcdefghij"
  @page "https://auth.openai.com/oauth/authorize?response_type=code&client_id=app_pear" <>
          "&redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback&state=" <> @state

  # The same CLI, asked for a sign-in in the browser.
  defp browser(ctx, url, finish) do
    vendor(ctx, @url, finish)
    challenge = ~s({"type":"chatgpt","loginId":"private_vendor_id","authUrl":"#{url}"})

    program =
      ctx.program
      |> File.read!()
      |> String.replace(~s('"chatgptDeviceCode"'), ~s('"chatgpt"'))
      |> String.replace(~r/\{"type":"chatgptDeviceCode".*?\}/, fn _ -> challenge end)

    File.write!(ctx.program, program)
  end

  @last "http://127.0.0.1:1455/success?id_token=pear_token"

  # Codex's own pages on this computer, which tell the test what they were
  # asked. The last one ends a sign-in, and another address ends it at once.
  defp codex_page(opts, status \\ 302, last \\ @last) do
    test = self()

    plug = fn conn ->
      send(test, {:visited, conn.port, conn.request_path, conn.query_string})
      moved = Plug.Conn.put_resp_header(conn, "location", last)

      if conn.request_path == "/success",
        do: Plug.Conn.send_resp(conn, 200, ""),
        else: Plug.Conn.send_resp(moved, status, "")
    end

    Keyword.put(opts, :req_options, plug: plug)
  end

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

  defp begin_browser(window), do: Map.put(begin(window), "method", "browser")

  defp answer(id, window, query),
    do: Map.merge(read(id, window), %{"type" => "coding_login_callback", "query" => query})

  # The app is on another computer than Codex, so it catches the browser's
  # answer there and the engine hands it to Codex here.
  test "a browser sign-in's answer goes to the Codex that waits for it, once", ctx do
    {_out, 0} = System.cmd("mkfifo", [Path.join(ctx.home, "gate")])
    browser(ctx, @page, "IFS= read -r passed < \"$HOME/gate\"\n" <> @signed_in)
    s = phone(%{ctx | opts: codex_page(ctx.opts)})
    assert {:ok, %{login_id: id, revision: 1}} = ask(s, begin_browser("window1"))
    assert {:ok, waiting} = ask(s, read(id, "window1"))
    assert %{state: :challenge, method: :browser, url: @page, expires_in_s: left} = waiting
    assert left in 1..600
    refute Map.has_key?(waiting, :code)
    [{pid, _}] = Registry.lookup(s.opts[:active], {:login, id})
    :ok = :sys.install(pid, {&seen/3, self()})

    # OpenAI may add to the state it was given.
    query = "code=pear_code&state=#{@state}.more"
    assert {:error, :not_found} = ask(%{s | device: "other"}, answer(id, "window1", query))
    assert {:error, :not_found} = ask(s, answer(id, "window2", query))
    assert {:ok, %{received: true}} = ask(s, answer(id, "window1", query))
    assert_receive {:visited, 1455, "/auth/callback", ^query}, 15_000
    assert_receive {:visited, 1455, "/success", ""}, 15_000
    assert {:ok, %{received: true}} = ask(s, answer(id, "window1", query))

    opened = CodingDriver.open_gate(Path.join(ctx.home, "gate"))
    assert_receive {:seen, {:coding_login, _, {:ok, _}}}, 15_000
    :ok = File.close(opened)
    refute_received {:visited, _, _, _}
    assert {:ok, %{state: :ready, account_label: "Example"}} = ask(s, read(id, "window1"))
  end

  # Any page can make a browser ask for an address on its own computer.
  test "an answer to another sign-in is refused, and this one waits on for its own", ctx do
    browser(ctx, @page, @cancel)
    s = phone(%{ctx | opts: codex_page(ctx.opts, 200)})
    assert {:ok, %{login_id: id}} = ask(s, begin_browser("window1"))

    for query <- ["code=pear_code&state=another_state_0123456789", "code=pear_code", "%zz"],
        do: assert({:error, :login_mismatch} = ask(s, answer(id, "window1", query)))

    refute_received {:visited, _, _, _}
    refused = "error=access_denied&state=#{@state}"
    assert {:ok, %{received: true}} = ask(s, answer(id, "window1", refused))
    assert_receive {:visited, 1455, "/auth/callback", ^refused}, 15_000
    cancel = %{read(id, "window1") | "type" => "coding_login_cancel"}
    assert {:ok, %{cancelled: true}} = ask(s, cancel)
    assert {:error, :not_found} = ask(s, answer(id, "window1", refused))
  end

  # Codex says itself how a sign-in ended, also where it sent the browser on
  # to a page of OpenAI's and shows none of its own.
  test "a sign-in whose last page is OpenAI's asks Codex for nothing more", ctx do
    {_out, 0} = System.cmd("mkfifo", [Path.join(ctx.home, "gate")])
    browser(ctx, @page, "IFS= read -r passed < \"$HOME/gate\"\n" <> @signed_in)
    opts = codex_page(ctx.opts, 302, "https://chatgpt.com/success?from=pear")
    s = phone(%{ctx | opts: opts})
    assert {:ok, %{login_id: id}} = ask(s, begin_browser("window1"))
    [{pid, _}] = Registry.lookup(s.opts[:active], {:login, id})
    :ok = :sys.install(pid, {&seen/3, self()})
    query = "code=pear_code&state=#{@state}"
    assert {:ok, %{received: true}} = ask(s, answer(id, "window1", query))
    assert_receive {:visited, 1455, "/auth/callback", ^query}, 15_000
    opened = CodingDriver.open_gate(Path.join(ctx.home, "gate"))
    assert_receive {:seen, {:coding_login, _, {:ok, _}}}, 15_000
    :ok = File.close(opened)
    refute_received {:visited, _, _, _}
  end

  # The browser has already been answered, so nothing would come any more:
  # Codex waits on after an answer it did not get, or that is not its own.
  test "an answer Codex did not take ends the sign-in, which can start again", ctx do
    lost = Keyword.put(ctx.opts, :req_options, plug: &Req.Test.transport_error(&1, :econnrefused))

    phone = phone(ctx)

    for {opts, word} <- [{lost, "not_sent"}, {codex_page(ctx.opts, 400), "HTTP 400"}] do
      browser(ctx, @page, @cancel)
      s = %{phone | opts: Keyword.put(phone.opts, :vendor_opts, opts)}
      assert {:ok, %{login_id: id}} = ask(s, begin_browser("window1"))
      [{pid, _}] = Registry.lookup(s.opts[:active], {:login, id})
      :ok = :sys.install(pid, {&seen/3, self()})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          query = "code=pear_code&state=#{@state}"
          assert {:ok, %{received: true}} = ask(s, answer(id, "window1", query))
          assert_receive {:seen, {:coding_login, _, {:error, :login_failed}}}, 15_000
        end)

      assert log =~ "Codex took no answer to its browser sign-in: #{word}\n"
      assert {:error, :login_failed} = ask(s, read(id, "window1"))
      assert {:ok, %{login_id: next}} = ask(s, begin_browser("window1"))
      assert next != id
      cancel = %{read(next, "window1") | "type" => "coding_login_cancel"}
      assert {:ok, %{cancelled: true}} = ask(s, cancel)
    end
  end

  # Ending Codex breaks the visit that waits for it, which says nothing new.
  test "a sign-in cancelled while Codex redeems the answer is cancelled", ctx do
    {_out, 0} = System.cmd("mkfifo", [Path.join(ctx.home, "gate")])

    slow =
      String.replace(
        @cancel,
        "echo '{\"id\":3",
        "IFS= read -r go < \"$HOME/gate\"; echo '{\"id\":3"
      )

    browser(ctx, @page, slow)
    test = self()

    redeeming = fn conn ->
      send(test, {:redeeming, self()})
      receive do: (:broken -> Req.Test.transport_error(conn, :closed))
    end

    s = phone(%{ctx | opts: Keyword.put(ctx.opts, :req_options, plug: redeeming)})
    assert {:ok, %{login_id: id}} = ask(s, begin_browser("window1"))
    query = "code=pear_code&state=#{@state}"
    assert {:ok, %{received: true}} = ask(s, answer(id, "window1", query))
    assert_receive {:redeeming, visit}, 15_000
    :ok = :sys.install(ctx.opts[:server], {&seen/3, test})
    cancel = %{read(id, "window1") | "type" => "coding_login_cancel"}
    asked = Task.async(fn -> Executor.call(s, cancel) end)
    assert_receive {:seen, {:"$gen_call", _, {:cancel, _, _}}}, 15_000
    send(visit, :broken)
    assert_receive {:seen, {:undelivered, _, :unknown}}, 15_000
    opened = CodingDriver.open_gate(Path.join(ctx.home, "gate"))
    assert {:ok, %{cancelled: true}} = Task.await(asked, 15_000)
    :ok = File.close(opened)
  end

  # Every coding process that starts after another restarts with it.
  test "a sign-in whose process went away has failed, and the next one starts", ctx do
    browser(ctx, @page, @cancel)
    s = phone(ctx)
    assert {:ok, %{login_id: id}} = ask(s, begin_browser("window1"))
    [{pid, _}] = Registry.lookup(s.opts[:active], {:login, id})
    :ok = :sys.install(pid, {&seen/3, self()})
    gone = ctx.opts[:server]
    :ok = stop_supervised(Login)
    assert_receive {:seen, {:DOWN, _, :process, ^gone, _}}, 15_000
    assert {:error, :login_failed} = ask(s, read(id, "window1"))
    # An exit would name the answer it was asked with.
    assert {:error, :login_failed} = Login.callback("any", "mac", "code=pear_code", server: gone)

    login = start_supervised!({Login, name: nil, task_supervisor: ctx.tasks})
    opts = Keyword.put(s.opts, :vendor_opts, Keyword.put(ctx.opts, :server, login))
    assert {:ok, %{login_id: next}} = ask(%{s | opts: opts}, begin_browser("window1"))
    assert next != id
  end

  # An app that asked for a page is never given a code, nor a phone a page.
  test "a sign-in that waits by one method is not taken up by the other", ctx do
    s = phone(ctx)

    for {program, first, other} <- [
          {&browser(ctx, @page, &1), begin_browser("window1"), begin("window2")},
          {&vendor(ctx, @url, &1), begin("window1"), begin_browser("window2")}
        ] do
      program.(@cancel)
      assert {:ok, %{login_id: id}} = ask(s, first)
      assert {:error, :login_pending} = ask(s, other)
      again = %{first | "action_window" => "window2"}
      assert {:ok, %{login_id: ^id}} = ask(s, again)
      cancel = %{read(id, "window2") | "type" => "coding_login_cancel"}
      assert {:ok, %{cancelled: true}} = ask(s, cancel)
    end
  end

  test "a sign-in by a code takes no browser's answer", ctx do
    vendor(ctx, @url, @cancel)
    s = phone(%{ctx | opts: codex_page(ctx.opts)})
    assert {:ok, %{login_id: id}} = ask(s, begin("window1"))
    query = "code=pear_code&state=#{@state}"
    assert {:error, :not_found} = ask(s, answer(id, "window1", query))
    refute_received {:visited, _, _, _}
  end

  test "a page that is not OpenAI's, or comes back elsewhere, reaches no browser", ctx do
    changes = [
      {"https://auth.openai.com/", "https://auth.openai.com.invalid/"},
      {"https://auth", "http://auth"},
      {"/oauth/authorize", "/oauth/other"},
      {"127.0.0.1", "192.0.2.7"},
      {"%3A1455", "%3A1460"},
      {"%2Fauth%2Fcallback", "%2Fother"},
      {@state, "short"}
    ]

    for {from, to} <- changes do
      browser(ctx, String.replace(@page, from, to), @cancel)
      opts = [method: :browser] ++ ctx.opts
      assert {:ok, id} = Login.begin("codex", "mac", opts)
      assert_receive {:coding_login, ^id, result}, 15_000
      assert result == {:error, :invalid_challenge}, "#{to} was taken"
    end
  end

  test "no status or crash report shows a browser's answer or what it must match", ctx do
    browser(ctx, @page, @cancel)
    s = phone(ctx)
    assert {:ok, %{login_id: id}} = ask(s, begin_browser("window1"))
    [{pid, _}] = Registry.lookup(s.opts[:active], {:login, id})

    for server <- [pid, ctx.opts[:server]],
        do: refute(inspect(:sys.get_status(server), limit: :infinity) =~ @state)
  end

  test "host-only Claude and managed Codex never initiate a device login", ctx do
    assert {:error, :host_sign_in_required} = Login.begin("claude", "phone", ctx.opts)

    assert {:error, :not_permitted} =
             Login.begin("codex", "phone", [deployment: :managed] ++ ctx.opts)
  end
end
