defmodule FermixCore.Coding.AccountCheckTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.AccountCheck
  alias FermixTestSupport.SafeRm

  @key {"home", "main", "codex"}
  @program {7, 1, 1, 90}
  @signed_in {@program, {1, 1, 1, 10}, :file}
  @switched {@program, {2, 2, 2, 10}, :file}

  setup do
    root = SafeRm.make_tmp_dir!("account-check")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    server = start_supervised!({AccountCheck, name: nil})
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
      profile_mark: fn _source -> Agent.get(mark, & &1) end
    ]

    %{root: root, vendor: [codex_home: root], opts: opts, mark: mark, answer: answer}
  end

  defp ready(id, version \\ "1.2.3"),
    do: %{vendor: "codex", ready: true, state: :ready, account_id: id, version: version}

  defp not_ready(state), do: %{vendor: "codex", ready: false, state: state}
  defp set(agent, value), do: Agent.update(agent, fn _ -> value end)
  defp current(ctx, key \\ @key), do: AccountCheck.current(key, ctx.vendor, ctx.opts)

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

  # On a Mac Claude Code's sign-in is in the keychain, and Codex can be told
  # to keep its own there: no file shows a change.
  test "a sign-in no file holds is asked for every time", ctx do
    claude = {"home", "main", "claude"}
    assert {:asked, _} = current(ctx, claude)
    assert {:asked, _} = current(ctx, claude)

    set(ctx.mark, {@program, :absent, :file})
    assert {:asked, _} = current(ctx)
    assert {:asked, _} = current(ctx)
  end

  # Asking a CLI for its version starts it, so a check that is asked for the
  # account alone starts one program, not two.
  test "a version is asked for again only once the program has changed", ctx do
    claude = {"home", "main", "claude"}
    assert {:asked, _} = current(ctx, claude)
    assert_received {:checked, "claude", nil}
    assert {:asked, _} = current(ctx, claude)
    assert_received {:checked, "claude", "1.2.3"}

    # Another sign-in is the same program, and another program is neither's.
    set(ctx.mark, @switched)
    assert {:asked, _} = current(ctx, claude)
    assert_received {:checked, "claude", "1.2.3"}

    set(ctx.mark, {{8, 2, 2, 91}, {2, 2, 2, 10}, :file})
    set(ctx.answer, ready("work", "1.2.4"))
    assert {:asked, _} = current(ctx, claude)
    assert_received {:checked, "claude", nil}
    assert {:asked, _} = current(ctx, claude)
    assert_received {:checked, "claude", "1.2.4"}
  end

  # A launcher that starts a newer program is itself unchanged.
  test "an explicit check asks for the version too, and what it finds is kept", ctx do
    claude = {"home", "main", "claude"}
    assert {:asked, _} = current(ctx, claude)
    assert_received {:checked, "claude", nil}
    set(ctx.answer, ready("work", "1.2.4"))
    assert %{version: "1.2.4"} = AccountCheck.ask(claude, ctx.vendor, ctx.opts)
    assert_received {:checked, "claude", nil}
    assert {:asked, _} = current(ctx, claude)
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
end
