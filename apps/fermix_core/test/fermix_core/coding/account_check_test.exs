defmodule FermixCore.Coding.AccountCheckTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixCore.Coding.Executor.AccountCheck
  alias FermixCore.Coding.Executor.AgentFacts
  alias FermixCore.Coding.Executor.UsageCheck
  alias FermixTestSupport.SafeRm

  @key {"home", "main", "codex"}
  @claude {"home", "main", "claude"}
  @program {7, 1, 1, 90}
  @signed_in {@program, {1, 1, 1, 10}, :file}
  @switched {@program, {2, 2, 2, 10}, :file}

  setup do
    root = SafeRm.make_tmp_dir!("account-check")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    tasks = start_supervised!(Task.Supervisor)
    server = start_supervised!({AccountCheck, name: nil, task_supervisor: tasks})
    :ok = :sys.install(server, {&reported/3, self()})
    registry = :"account_check_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    {:ok, _} = Registry.register(registry, {:index, "home", "main"}, :desktop)
    mark = start_supervised!({Agent, fn -> @signed_in end}, id: :mark)
    answer = start_supervised!({Agent, fn -> ready("work") end}, id: :answer)
    test = self()

    check = fn vendor, opts ->
      send(test, {:checked, vendor, opts[:version]})
      Agent.get(answer, & &1)
    end

    opts = [
      account_check: server,
      check: check,
      profile_mark: fn _source -> Agent.get(mark, & &1) end,
      agent_facts: start_supervised!({AgentFacts, name: nil}),
      registry: registry
    ]

    ctx = %{root: root, vendor: [codex_home: root], opts: opts, mark: mark, answer: answer}
    Map.put(ctx, :server, server)
  end

  # The server's own word that it was asked, and that it is done with a message
  # nobody waits on, such as a check's end.
  defp reported(test, {:in, {:"$gen_call", _from, _request}}, _name),
    do: send(test, :asked) && test

  defp reported(test, {:noreply, _state}, _name), do: send(test, :taken_in) && test
  defp reported(test, _event, _name), do: test

  defp ready(id, version \\ "1.2.3"),
    do: %{vendor: "codex", ready: true, state: :ready, account_id: id, version: version}

  defp not_ready(state), do: %{vendor: "codex", ready: false, state: state}
  defp set(agent, value), do: Agent.update(agent, fn _ -> value end)
  defp current(ctx, key \\ @key), do: AccountCheck.current(key, ctx.vendor, ctx.opts)

  # What a view of `folder` is given of the sign-in of `key`.
  defp shown(ctx, key, folder \\ "folder") do
    test = self()

    view = %{
      scope: %{home: "home", owner: "main", executor_id: "lab", opts: ctx.opts},
      folder_id: folder,
      record: fn found -> send(test, {:recorded, found[:account_id] || found.state}) && :ok end
    }

    AccountCheck.shown(key, ctx.vendor, ctx.opts, view)
  end

  # A CLI that answers each check only once the test lets it.
  defp held(ctx) do
    test = self()

    check = fn _vendor, _opts ->
      send(test, {:checking, self()})

      receive do
        {:answer, found} -> found
        :crash -> raise "no answer"
      after
        10_000 -> raise "the test never answered the check"
      end
    end

    put_in(ctx.opts[:check], check)
  end

  defp under_way(ctx), do: map_size(:sys.get_state(ctx.server).checks)

  # The check `checker` runs has ended, and what it found is taken in.
  defp ended(ctx, checker, word) do
    running = under_way(ctx)
    send(checker, word)
    down_to(ctx, running - 1)
  end

  # Every check a view left behind it has.
  defp settled(ctx), do: down_to(ctx, 0)

  defp down_to(ctx, left) do
    if under_way(ctx) > left do
      assert_receive :taken_in
      down_to(ctx, left)
    end
  end

  test "a ready answer is reused until the sign-in's mark changes", ctx do
    assert {:asked, %{account_id: "work"}} = current(ctx)
    assert_received {:checked, "codex", _}
    set(ctx.answer, ready("home"))
    assert {:kept, %{account_id: "work"}} = current(ctx)
    refute_received {:checked, _, _}

    set(ctx.mark, @switched)
    assert {:asked, %{account_id: "home"}} = current(ctx)
    assert {:kept, %{account_id: "home"}} = current(ctx)
  end

  test "a failure is never reused, and one that finds no sign-in drops the kept answer", ctx do
    set(ctx.answer, not_ready(:unverified))
    assert {:asked, %{state: :unverified}} = current(ctx)
    assert {:asked, %{state: :unverified}} = current(ctx)

    set(ctx.answer, ready("work"))
    assert {:asked, _} = current(ctx)

    # A check that could not finish proves nothing about the sign-in.
    for state <- [:unverified, :worker_unavailable] do
      set(ctx.answer, not_ready(state))
      assert %{state: ^state} = AccountCheck.ask(@key, ctx.vendor, ctx.opts)
      assert {:kept, %{account_id: "work"}} = current(ctx)
    end

    set(ctx.answer, not_ready(:signed_out))
    assert %{state: :signed_out} = AccountCheck.ask(@key, ctx.vendor, ctx.opts)
    assert {:asked, %{state: :signed_out}} = current(ctx)
  end

  test "an explicit check asks though an answer is kept, and its answer is kept next", ctx do
    assert {:asked, _} = current(ctx)
    set(ctx.answer, ready("home"))
    assert %{account_id: "home"} = AccountCheck.ask(@key, ctx.vendor, ctx.opts)
    assert {:kept, %{account_id: "home"}} = current(ctx)
  end

  test "a sign-in that changes during a check is not taken for the one it answered", ctx do
    slow = fn _vendor, _opts ->
      set(ctx.mark, @switched)
      ready("work")
    end

    opts = Keyword.put(ctx.opts, :check, slow)
    assert %{account_id: "work"} = AccountCheck.ask(@key, ctx.vendor, opts)
    set(ctx.answer, ready("home"))
    assert {:asked, %{account_id: "home"}} = current(ctx)
  end

  test "an answer belongs to its home, its owner and its profile", ctx do
    assert {:asked, _} = current(ctx)
    assert {:asked, _} = current(ctx, {"other", "main", "codex"})
    assert {:asked, _} = current(ctx, {"home", "other", "codex"})
    other = [codex_home: Path.join(ctx.root, "other")]
    assert {:asked, _} = AccountCheck.current(@key, other, ctx.opts)
  end

  test "a forgotten answer is asked for again", ctx do
    assert {:asked, _} = current(ctx)
    assert :ok = AccountCheck.forget(@key, ctx.opts)
    assert {:asked, _} = current(ctx)
  end

  # What is left of a plan is one account's (`UsageCheck`).
  test "what is left of its plan is forgotten with a sign-in, and with one found changed", ctx do
    usage = start_supervised!({UsageCheck, name: nil})
    lab = %{home: "home", owner: "main", executor_id: "lab"}
    week = %{minutes: 10_080, model: nil, used: 40, opens_at: nil, mark: :ok}
    ctx = put_in(ctx.opts[:usage_check], usage)
    ctx = put_in(ctx.opts[:ask_usage], fn _vendor, _opts -> {:ok, [week]} end)
    work = Map.put(ready("work"), :billing, :subscription)

    scope = Map.put(lab, :opts, ctx.opts)

    read = fn ->
      assert {_, %{limits: [^week]}} = UsageCheck.beside(@claude, [], scope, fn -> work end)
      assert map_size(:sys.get_state(usage).held) == 1
      assert_received {:coding_usage, "lab", "claude", %{limits: [_]}}
    end

    read.()
    assert :ok = AccountCheck.forget(@claude, ctx.opts)
    assert :sys.get_state(usage).held == %{}
    assert_received {:coding_usage, "lab", "claude", nil}

    read.()
    assert %{account_id: "work"} = shown(ctx, @claude)
    set(ctx.answer, ready("home"))
    assert %{account_id: "work"} = shown(ctx, @claude)
    settled(ctx)
    assert_received {:coding_options, "lab", "claude", "folder"}
    assert :sys.get_state(usage).held == %{}
    assert_received {:coding_usage, "lab", "claude", nil}
    refute_received {:coding_usage, _, _, _}
  end

  # A turn does not wait for its word that the CLI is signed out to be taken
  # in: a check that begins after the word was given is the newer of the two,
  # however late the word is read.
  test "a check that began after an answer was forgotten counts, however busy the server", ctx do
    assert {:asked, _} = current(ctx)
    :ok = :sys.suspend(ctx.server)
    :ok = AccountCheck.forget(@key, ctx.opts)

    check = fn _vendor, _opts ->
      :ok = :sys.resume(ctx.server)
      ready("home")
    end

    opts = Keyword.put(ctx.opts, :check, check)
    assert %{account_id: "home"} = AccountCheck.ask(@key, ctx.vendor, opts)
    assert {:kept, %{account_id: "home"}} = current(ctx)
  end

  # On a Mac Claude Code's sign-in is in the keychain, and Codex can be told
  # to keep its own there: no file shows a change.
  test "a sign-in no file holds is asked for every time", ctx do
    assert {:asked, _} = current(ctx, @claude)
    assert {:asked, _} = current(ctx, @claude)

    set(ctx.mark, {@program, :absent, :file})
    assert {:asked, _} = current(ctx)
    assert {:asked, _} = current(ctx)
  end

  # Asking a CLI for its version starts it, so a check that is asked for the
  # account alone starts one program, not two.
  test "a version is asked for again only once the program has changed", ctx do
    assert {:asked, _} = current(ctx, @claude)
    assert_received {:checked, "claude", nil}
    assert {:asked, _} = current(ctx, @claude)
    assert_received {:checked, "claude", "1.2.3"}

    # Another sign-in is the same program, and another program is neither's.
    set(ctx.mark, @switched)
    assert {:asked, _} = current(ctx, @claude)
    assert_received {:checked, "claude", "1.2.3"}

    set(ctx.mark, {{8, 2, 2, 91}, {2, 2, 2, 10}, :file})
    set(ctx.answer, ready("work", "1.2.4"))
    assert {:asked, _} = current(ctx, @claude)
    assert_received {:checked, "claude", nil}
    assert {:asked, _} = current(ctx, @claude)
    assert_received {:checked, "claude", "1.2.4"}
  end

  # A launcher that starts a newer program is itself unchanged.
  test "an explicit check asks for the version too, and what it finds is kept", ctx do
    assert {:asked, _} = current(ctx, @claude)
    assert_received {:checked, "claude", nil}
    set(ctx.answer, ready("work", "1.2.4"))
    assert %{version: "1.2.4"} = AccountCheck.ask(@claude, ctx.vendor, ctx.opts)
    assert_received {:checked, "claude", nil}
    assert {:asked, _} = current(ctx, @claude)
    assert_received {:checked, "claude", "1.2.4"}
  end

  test "a sign-in that ends leaves the version, and a check with no version leaves the last",
       ctx do
    assert {:asked, _} = current(ctx)
    assert_received {:checked, "codex", nil}
    assert :ok = AccountCheck.forget(@key, ctx.opts)
    set(ctx.answer, not_ready(:unverified))
    assert {:asked, _} = current(ctx)
    assert_received {:checked, "codex", "1.2.3"}
    assert {:asked, _} = current(ctx)
    assert_received {:checked, "codex", "1.2.3"}
  end

  test "with no program to know again nothing is kept", ctx do
    set(ctx.mark, {:cli_unavailable, {1, 1, 1, 10}, :file})
    for _ <- 1..2, do: assert({:asked, _} = current(ctx))
    assert_received {:checked, "codex", nil}
    assert_received {:checked, "codex", nil}
  end

  test "the mark is the sign-in file's own, of the program that is asked", ctx do
    program = Path.join(ctx.root, "codex-cli")
    File.write!(program, "the first program")
    vendor = [find_executable: fn "codex" -> program end] ++ ctx.vendor

    current = fn ->
      AccountCheck.current(@key, vendor, Keyword.delete(ctx.opts, :profile_mark))
    end

    file = Path.join(ctx.root, "auth.json")
    assert {:asked, _} = current.()
    assert {:asked, _} = current.()

    File.write!(file, "{}")
    assert {:asked, _} = current.()
    assert {:kept, _} = current.()

    File.write!(file, ~s({"switched":true}))
    assert {:asked, _} = current.()
    assert {:kept, _} = current.()
    assert_received {:checked, "codex", nil}
    for _ <- 1..3, do: assert_received({:checked, "codex", "1.2.3"})

    File.write!(program, "another program")
    assert {:asked, _} = current.()
    assert_received {:checked, "codex", nil}
  end

  # Asking Claude Code for its account took most of a second, which the menus
  # waited for each time a session was opened.
  test "a view is given the last ready answer while its check is still under way", ctx do
    assert %{account_id: "work"} = shown(ctx, @claude)
    assert_received {:checked, "claude", nil}
    assert_received {:recorded, "work"}

    slow = held(ctx)
    assert %{account_id: "work"} = shown(slow, @claude)
    assert_receive {:checking, checker}
    refute_received {:recorded, _}
    ended(ctx, checker, {:answer, ready("work")})
    assert_received {:recorded, "work"}
    refute_received {:coding_options, _, _, _}
  end

  test "however many views are given one answer, one check runs behind them", ctx do
    assert %{account_id: "work"} = shown(ctx, @claude)
    slow = held(ctx)

    for n <- 1..6, do: assert(%{account_id: "work"} = shown(slow, @claude, "folder-#{n}"))
    assert_receive {:checking, checker}
    assert under_way(ctx) == 1
    ended(ctx, checker, {:answer, ready("work")})
    refute_received {:checking, _}

    # The next one has its own.
    assert %{account_id: "work"} = shown(slow, @claude)
    assert_receive {:checking, checker}
    ended(ctx, checker, {:answer, ready("work")})
  end

  test "views with nothing kept wait for one check together", ctx do
    slow = held(ctx)
    views = for _ <- 1..6, do: Task.async(fn -> shown(slow, @claude) end)
    for _ <- 1..6, do: assert_receive(:asked)
    assert_receive {:checking, checker}
    send(checker, {:answer, ready("work")})
    for view <- views, do: assert(%{account_id: "work"} = Task.await(view, 10_000))
    refute_received {:checking, _}
    assert under_way(ctx) == 0
  end

  test "another account found behind is told once to each folder given the old one", ctx do
    assert %{account_id: "work"} = shown(ctx, @claude)
    slow = held(ctx)
    for folder <- ~w(a b a), do: assert(%{account_id: "work"} = shown(slow, @claude, folder))
    assert_receive {:checking, checker}
    refute_received {:coding_options, _, _, _}
    ended(ctx, checker, {:answer, ready("home")})
    assert_received {:recorded, "home"}

    for folder <- ~w(a b), do: assert_received({:coding_options, "lab", "claude", ^folder})
    refute_received {:coding_options, _, _, _}

    # The next view is given the new account, which its own check finds again.
    set(ctx.answer, ready("home"))
    assert %{account_id: "home"} = shown(ctx, @claude, "a")
    settled(ctx)
    refute_received {:coding_options, _, _, _}
  end

  test "a sign-out found behind is told, and the next view waits for a check", ctx do
    assert %{account_id: "work"} = shown(ctx, @claude)
    set(ctx.answer, not_ready(:signed_out))
    assert %{account_id: "work"} = shown(ctx, @claude)
    settled(ctx)
    assert_received {:recorded, :signed_out}
    assert_received {:coding_options, "lab", "claude", "folder"}

    assert %{ready: false, state: :signed_out} = shown(ctx, @claude)
    settled(ctx)
    refute_received {:coding_options, _, _, _}
  end

  test "a check behind that fails or crashes proves nothing and is logged", ctx do
    assert %{account_id: "work"} = shown(ctx, @claude)
    slow = held(ctx)

    for {word, why} <- [
          {{:answer, not_ready(:unverified)}, "unverified"},
          {{:answer, not_ready(:worker_unavailable)}, "worker_unavailable"},
          {{:answer, {:error, :store_unavailable}}, ":store_unavailable"},
          {:crash, "it crashed"}
        ] do
      assert %{account_id: "work"} = shown(slow, @claude)
      assert_receive {:checking, checker}
      log = capture_log(fn -> ended(ctx, checker, word) end)
      assert log =~ "sign-in check for claude proved nothing: #{why}"
    end

    refute_received {:coding_options, _, _, _}
    assert %{account_id: "work"} = shown(ctx, @claude)
    settled(ctx)
  end

  test "a view that waits for a check that crashes is answered with a failure", ctx do
    slow = held(ctx)
    view = Task.async(fn -> shown(slow, @claude) end)
    assert_receive {:checking, checker}
    log = capture_log(fn -> ended(ctx, checker, :crash) end)
    assert {:error, :operation_failed} = Task.await(view, 10_000)
    assert log =~ "it crashed"
  end

  # What a check found counts once it is recorded, as it does for a Send.
  test "a check that could not be recorded changes nothing", ctx do
    assert %{account_id: "work"} = shown(ctx, @claude)
    set(ctx.answer, ready("home"))
    scope = %{home: "home", owner: "main", executor_id: "lab", opts: ctx.opts}
    view = %{scope: scope, folder_id: "folder", record: fn _ -> {:error, :unavailable} end}

    log =
      capture_log(fn ->
        assert %{account_id: "work"} = AccountCheck.shown(@claude, ctx.vendor, ctx.opts, view)
        settled(ctx)
      end)

    assert log =~ "sign-in check for claude proved nothing: :unavailable"
    refute_received {:coding_options, _, _, _}
    # With nothing kept the view itself says so.
    :ok = AccountCheck.forget(@claude, ctx.opts)
    ask = fn -> AccountCheck.shown(@claude, ctx.vendor, ctx.opts, view) end
    assert capture_log(fn -> assert {:error, :unavailable} = ask.() end) =~ "proved nothing"
  end

  test "what acts still asks a CLI whose sign-in no file proves, though an answer is kept", ctx do
    assert %{account_id: "work"} = shown(ctx, @claude)
    assert_received {:checked, "claude", nil}

    for _ <- 1..2 do
      assert {:asked, %{account_id: "work"}} = current(ctx, @claude)
      assert_received {:checked, "claude", "1.2.3"}
    end

    set(ctx.mark, {@program, :absent, :file})
    assert %{account_id: "work"} = shown(ctx, @key)
    assert_received {:checked, "codex", nil}
    assert {:asked, _} = current(ctx)
    assert_received {:checked, "codex", "1.2.3"}
  end

  test "a view of a Codex whose sign-in file proves the answer needs no check behind it", ctx do
    assert %{account_id: "work"} = shown(ctx, @key)
    assert_received {:checked, "codex", nil}
    assert %{account_id: "work"} = shown(ctx, @key)
    settled(ctx)
    refute_received {:checked, _, _}

    # In the keyring no file proves it.
    set(ctx.mark, {@program, :absent, :file})
    assert %{account_id: "work"} = shown(ctx, @key)
    assert_received {:checked, "codex", "1.2.3"}
    assert %{account_id: "work"} = shown(ctx, @key)
    settled(ctx)
    assert_received {:checked, "codex", "1.2.3"}
  end

  test "the answer of a check made for anything else serves the first view", ctx do
    assert %{account_id: "work"} = AccountCheck.ask(@claude, ctx.vendor, ctx.opts)
    slow = held(ctx)
    assert %{account_id: "work"} = shown(slow, @claude)
    assert_receive {:checking, checker}
    ended(ctx, checker, {:answer, ready("work")})
  end

  test "a view waits for a check once the program or the profile's mark has changed", ctx do
    assert %{account_id: "work"} = shown(ctx, @claude)

    for mark <- [@switched, {{8, 2, 2, 91}, {2, 2, 2, 10}, :file}, {@program, :absent, {3, 3}}] do
      set(ctx.mark, mark)
      set(ctx.answer, ready(inspect(mark)))
      assert %{account_id: account} = shown(ctx, @claude)
      assert account == inspect(mark)
    end
  end

  # The check behind began under the mark the view was given its answer for.
  test "a sign-in file that changes during a check behind is not taken for the one it answered",
       ctx do
    assert %{account_id: "work"} = shown(ctx, @claude)
    slow = held(ctx)
    assert %{account_id: "work"} = shown(slow, @claude)
    assert_receive {:checking, first}
    set(ctx.mark, @switched)

    # A view on the new file waits for a check of its own.
    view = Task.async(fn -> shown(slow, @claude) end)
    assert_receive {:checking, second}
    ended(ctx, first, {:answer, ready("work")})
    ended(ctx, second, {:answer, ready("home")})
    assert %{account_id: "home"} = Task.await(view, 10_000)

    set(ctx.answer, ready("home"))
    assert %{account_id: "home"} = shown(ctx, @claude)
    settled(ctx)
  end

  # No file shows a switch in the keychain, so only the order of the checks
  # says which answer is the newer one.
  test "a check that began before a newer answer does not take its place", ctx do
    assert %{account_id: "work"} = shown(ctx, @claude)
    assert_received {:recorded, "work"}
    slow = held(ctx)
    assert %{account_id: "work"} = shown(slow, @claude)
    assert_receive {:checking, checker}

    set(ctx.answer, ready("home"))
    assert {:asked, %{account_id: "home"}} = current(ctx, @claude)
    ended(ctx, checker, {:answer, ready("work")})
    # Recorded, it would move the sign-in alert back to that account.
    refute_received {:recorded, _}
    # The view was given what no longer stands.
    assert_received {:coding_options, "lab", "claude", "folder"}

    assert %{account_id: "home"} = shown(ctx, @claude)
    settled(ctx)
    refute_received {:coding_options, _, _, _}
  end

  # What the older one found is no evidence of the sign-in now: recorded, it
  # would move the owner's sign-in alert back.
  test "a check for a turn that a newer one overtook answers it and is not to be recorded", ctx do
    slow = held(ctx)
    turn = Task.async(fn -> current(slow) end)
    assert_receive {:checking, older}
    set(ctx.answer, ready("home"))
    assert {:asked, %{account_id: "home"}} = current(ctx)
    send(older, {:answer, ready("work")})
    assert {:kept, %{account_id: "work"}} = Task.await(turn, 10_000)
    assert {:kept, %{account_id: "home"}} = current(ctx)
  end

  # A turn found the CLI signed out: a check that began before it may still
  # say ready.
  test "a forget during a check behind outlives it, and a view after it has its own", ctx do
    assert %{account_id: "work"} = shown(ctx, @claude)
    assert_received {:recorded, "work"}
    slow = held(ctx)
    assert %{account_id: "work"} = shown(slow, @claude)
    assert_receive {:checking, before}
    :ok = AccountCheck.forget(@claude, ctx.opts)

    view = Task.async(fn -> shown(slow, @claude) end)
    assert_receive {:checking, later}
    ended(ctx, before, {:answer, ready("work")})
    assert_received {:coding_options, "lab", "claude", "folder"}
    assert under_way(ctx) == 1
    # Recorded, it would withdraw the alert that turn raised.
    refute_received {:recorded, _}
    ended(ctx, later, {:answer, not_ready(:signed_out)})
    assert %{state: :signed_out} = Task.await(view, 10_000)

    set(ctx.answer, not_ready(:signed_out))
    assert %{state: :signed_out} = shown(ctx, @claude)
  end

  test "nothing is kept of a view with no program to know again", ctx do
    set(ctx.mark, {:cli_unavailable, :absent, :file})
    set(ctx.answer, not_ready(:missing))

    for _ <- 1..2 do
      assert %{state: :missing} = shown(ctx, @claude)
      assert_received {:checked, "claude", nil}
      assert_received {:recorded, :missing}
    end

    assert under_way(ctx) == 0
  end
end
