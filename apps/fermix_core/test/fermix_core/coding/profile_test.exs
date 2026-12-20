defmodule FermixCore.Coding.ProfileTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.CodingStore

  alias FermixTestSupport.SafeRm

  setup do
    root = SafeRm.make_tmp_dir!("profile")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    store = CodingStore.start!()
    {:ok, executor} = MachineStore.operation(:executor_id, server: store)

    s = %{
      home: "home",
      owner: "main",
      executor_id: executor,
      vendor: "claude",
      account_id: "work",
      generation: "a"
    }

    row = %{
      native_id: "native",
      cwd: "/test",
      root: "/test",
      source: "cli",
      updated_at: 1,
      folder_id: "granted",
      title: "Owner session"
    }

    assert {:ok, :active} = call(store, {:activate, s})
    assert {:ok, 1} = call(store, {:page, s, [row], nil, :complete})
    assert {:ok, :approved} = call(store, {:grant, s, "granted", 1})
    assert {:ok, %{rows: [entry]}} = call(store, {:list, s, %{}})
    %{store: store, s: s, entry: entry, root: root}
  end

  test "a failed sign-in probe pauses the existing source until the same account verifies", c do
    index = restore(c, fn -> exit(:shutdown) end)
    assert_receive {:checked, "work"}
    assert_receive {:reported, {:error, _}}
    assert {:ok, [%{account_id: "work"}]} = call(c.store, :sources)
    assert {:error, :account_checking} = call(c.store, {:open, c.s, c.entry.task_id})
    refute_received :watching
    assert :ok = Index.activate(c.s, index)
    assert {:ok, %{title: "Owner session"}} = call(c.store, {:open, c.s, c.entry.task_id})
  end

  test "a replaced account cannot resume discovery or read the old owner's provider rows", c do
    i = restore(c, fn -> %{ready: true, account_id: "other"} end)
    assert_receive {:checked, "work"}
    assert_receive {:reported, {:error, :account_changed}}
    assert Index.status(i) == %{}
    assert {:ok, %{rows: []}} = call(c.store, {:list, c.s, %{}})
    assert {:error, :account_changed} = call(c.store, {:open, c.s, c.entry.task_id})
    refute_received :watching
    refute_received :scanned
  end

  test "opening during identity verification never asks again for a granted directory", c do
    assert {:ok, :paused} = call(c.store, {:pause, c.s, :checking})
    assert {:error, :account_checking} = call(c.store, {:open, c.s, c.entry.task_id})
    assert {:ok, :active} = call(c.store, {:activate, c.s})
    assert {:ok, %{native_id: "native"}} = call(c.store, {:open, c.s, c.entry.task_id})
  end

  test "a missing CLI leaves a removable, unavailable entry and no reader, then a new validation restores it",
       c do
    i = restore(c, fn -> %{ready: false, state: :missing} end)
    assert_receive {:checked, "work"}
    assert_receive {:reported, {:error, :missing}}
    assert Index.status(i) == %{}

    assert {:ok, %{rows: [%{restriction: "missing_cli", restricted: true} = entry]}} =
             call(c.store, {:list, c.s, %{}})

    assert {:error, :cli_unavailable} = call(c.store, {:open, c.s, entry.task_id})
    assert {:error, :account_changed} = call(c.store, {:profile, c.s, "claude", "work"})
    refute_received :watching
    assert :ok = Index.activate(c.s, i)
    assert_receive :watching
    assert_receive :scanned
    assert {:ok, %{title: "Owner session"}} = call(c.store, {:open, c.s, entry.task_id})
  end

  test "an unchanged profile never wakes a CLI on quiet repairs and a changed sign-in is checked before scanning",
       c do
    auth = start_supervised!({Agent, fn -> :ok end})
    state = fn -> Agent.get(auth, & &1) end

    check = fn ->
      if state.() == :ok,
        do: %{ready: true, account_id: "work"},
        else: %{ready: false, state: :signed_out}
    end

    i = restore(c, check, state)
    assert_receive {:checked, "work"}
    assert_receive :watching
    assert_receive :scanned
    assert_receive {:reported, {:ok, _}}

    for _ <- 1..3 do
      Index.repair(i)
      assert_receive {:reported, {:ok, %{reads: 0}}}, 10_000
      refute_received {:checked, _}
    end

    Agent.update(auth, fn _ -> :expired end)
    Index.repair(i)
    assert_receive {:checked, "work"}, 10_000
    assert_receive {:reported, {:error, :signed_out}}
    assert Index.status(i) == %{}
    refute_received :scanned
  end

  defp restore(c, answer, stamp \\ fn -> :initial end) do
    test = self()

    start_supervised!(
      {Index,
       name: nil,
       store: c.store,
       enabled?: fn -> true end,
       linked?: false,
       source_opts: [claude_config_dir: c.root],
       profile_mark: fn _ -> stamp.() end,
       check: fn "claude", opts ->
         send(test, {:checked, opts[:expected_account]})
         answer.()
       end,
       watch: fn _ ->
         send(test, :watching)
         {:ok, []}
       end,
       report: fn _, r -> send(test, {:reported, r}) end,
       scan: fn _, _, _ ->
         send(test, :scanned)
         {:ok, %{changed: 0}}
       end}
    )
  end

  defp call(store, op), do: MachineStore.operation({:catalog, op}, server: store)
end
