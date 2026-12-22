defmodule FermixCore.Coding.AccountCheckTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.AccountCheck
  alias FermixTestSupport.SafeRm

  @key {"home", "main", "codex"}
  @signed_in {:program, {1, 1, 1, 10}, :file}
  @switched {:program, {2, 2, 2, 10}, :file}

  setup do
    root = SafeRm.make_tmp_dir!("account-check")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    server = start_supervised!({AccountCheck, name: nil})
    mark = start_supervised!({Agent, fn -> @signed_in end}, id: :mark)
    answer = start_supervised!({Agent, fn -> ready("work") end}, id: :answer)
    test = self()

    check = fn vendor, opts ->
      send(test, {:checked, vendor, opts[:codex_home]})
      Agent.get(answer, & &1)
    end

    opts = [
      account_check: server,
      check: check,
      profile_mark: fn _source -> Agent.get(mark, & &1) end
    ]

    %{root: root, vendor: [codex_home: root], opts: opts, mark: mark, answer: answer}
  end

  defp ready(id), do: %{vendor: "codex", ready: true, state: :ready, account_id: id}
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

    set(ctx.mark, {:program, :absent, :file})
    assert {:asked, _} = current(ctx)
    assert {:asked, _} = current(ctx)
  end

  test "the mark is the sign-in file's own", ctx do
    file = Path.join(ctx.root, "auth.json")
    real = Keyword.delete(ctx.opts, :profile_mark)
    assert {:asked, _} = AccountCheck.current(@key, ctx.vendor, real)
    assert {:asked, _} = AccountCheck.current(@key, ctx.vendor, real)

    File.write!(file, "{}")
    assert {:asked, _} = AccountCheck.current(@key, ctx.vendor, real)
    assert {:kept, _} = AccountCheck.current(@key, ctx.vendor, real)

    File.write!(file, ~s({"switched":true}))
    assert {:asked, _} = AccountCheck.current(@key, ctx.vendor, real)
  end
end
