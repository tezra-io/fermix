defmodule FermixCore.Coding.ProfileTest do
  use ExUnit.Case, async: true
  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Harness.MachineStore
  alias FermixCore.StoreSql
  alias FermixTestSupport.CodingStore

  alias FermixTestSupport.SafeRm

  # The Index checks, watches, scans and reports from processes of its own,
  # with store writes between, so any of its messages can come late.
  @index_ms 15_000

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

  # A probe that failed proves nothing about the sign-in: it changes no
  # source and hides no session, and the next sign-in change checks again.
  test "a failed sign-in probe leaves the source and its sessions as they are", c do
    {stamp, mark} = settable(:initial)
    {answer, check} = settable(:crash)
    i = restore(c, fn -> answer(check) end, mark)
    assert_receive :checked, @index_ms
    assert_receive {:reported, {:error, _}}, @index_ms
    assert_receive :watching, @index_ms
    assert %{{"home", "main", "claude"} => _} = Index.status(i)
    id = c.entry.task_id
    assert {:ok, %{rows: [%{task_id: ^id, restricted: false}]}} = call(c.store, {:list, c.s, %{}})
    assert {:ok, %{title: "Owner session"}} = call(c.store, {:open, c.s, id})
    assert {:ok, "a"} = call(c.store, {:profile, c.s, "claude"})

    Agent.update(answer, fn _ -> %{ready: true, account_id: "work"} end)
    Agent.update(stamp, fn _ -> :signed_in_again end)
    Index.repair(i)
    assert_receive :checked, @index_ms
    assert_receive {:reported, {:ok, _}}, @index_ms
    assert {:ok, %{title: "Owner session"}} = call(c.store, {:open, c.s, id})
  end

  # Signing out of one account and into another is a moment with no account
  # at all: the sessions, the recaps they owe and the watch all stay, a Send
  # meanwhile is the only thing refused, and the next sign-in is taken up
  # with no app asking.
  test "a sign-out between two accounts keeps every session listed and the recap it owes, unasked",
       c do
    project_row = %{
      native_id: "native-p",
      cwd: "/test",
      root: "/test",
      source: "cli",
      updated_at: System.os_time(:second) + 60,
      folder_id: "granted",
      project_id: "checkout",
      title: "Project session"
    }

    projects = {:recaps, {:projects, c.s, %{"checkout" => 1}}}
    assert {:ok, :kept} = MachineStore.operation(projects, server: c.store)
    assert {:ok, 1} = call(c.store, {:page, c.s, [project_row], nil, :complete})
    assert [[_task, due]] = owed = owed(c)
    assert is_integer(due)

    {stamp, mark} = settable(:work)
    {answer, check} = settable(%{ready: true, account_id: "work"})
    i = restore(c, fn -> answer(check) end, mark)
    assert_receive {:reported, {:ok, _}}, @index_ms
    listed = listed(c)
    assert length(listed) == 2

    Agent.update(answer, fn _ -> %{ready: false, state: :signed_out} end)
    Agent.update(stamp, fn _ -> :signed_out end)
    Index.repair(i)
    assert_receive {:reported, {:error, :signed_out}}, @index_ms
    assert listed(c) == listed
    assert %{{"home", "main", "claude"} => _} = Index.status(i)
    assert {:ok, "a"} = call(c.store, {:profile, c.s, "claude"})

    Index.repair(i)
    assert_receive {:reported, {:ok, _}}, @index_ms
    assert listed(c) == listed

    Agent.update(answer, fn _ -> %{ready: true, account_id: "home"} end)
    Agent.update(stamp, fn _ -> :home end)
    Index.repair(i)
    assert_receive {:reported, {:ok, _}}, @index_ms
    assert listed(c) == listed
    assert owed(c) == owed
  end

  test "after the CLI signs in to another account, its sessions stay listed and open and discovery goes on",
       c do
    i = restore(c, fn -> %{ready: true, account_id: "other"} end)
    assert_receive :checked, @index_ms
    assert_receive :watching, @index_ms
    assert_receive :scanned, @index_ms
    assert_receive {:reported, {:ok, _}}, @index_ms
    assert %{{"home", "main", "claude"} => _} = Index.status(i)
    id = c.entry.task_id
    assert {:ok, %{rows: [%{task_id: ^id}]}} = call(c.store, {:list, c.s, %{}})
    assert {:ok, %{title: "Owner session"}} = call(c.store, {:open, c.s, id})
    assert {:ok, "a"} = call(c.store, {:profile, c.s, "claude"})
  end

  test "a missing CLI leaves a removable, unavailable entry and no reader, then a new validation restores it",
       c do
    i = restore(c, fn -> %{ready: false, state: :missing} end)
    assert_receive :checked, @index_ms
    assert_receive {:reported, {:error, :missing}}, @index_ms
    assert Index.status(i) == %{}

    assert {:ok, %{rows: [%{restriction: "missing_cli", restricted: true} = entry]}} =
             call(c.store, {:list, c.s, %{}})

    assert {:error, :cli_unavailable} = call(c.store, {:open, c.s, entry.task_id})
    assert {:error, :cli_unavailable} = call(c.store, {:profile, c.s, "claude"})
    refute_received :watching
    assert :ok = Index.activate(c.s, i)
    assert_receive :watching, @index_ms
    assert_receive :scanned, @index_ms
    assert {:ok, %{title: "Owner session"}} = call(c.store, {:open, c.s, entry.task_id})
  end

  test "an unchanged profile never wakes a CLI on quiet repairs and a changed sign-in is checked before scanning",
       c do
    auth = start_supervised!({Agent, fn -> :ok end})
    state = fn -> Agent.get(auth, & &1) end
    test = self()

    # The check of the changed sign-in answers only once the test lets it.
    check = fn ->
      if state.() == :ok do
        %{ready: true, account_id: "work"}
      else
        send(test, {:asked, self()})
        receive do: (:answer -> %{ready: false, state: :signed_out})
      end
    end

    i = restore(c, check, state)
    assert_receive :checked, @index_ms
    assert_receive :watching, @index_ms
    assert_receive :scanned, @index_ms
    assert_receive {:reported, {:ok, _}}, @index_ms

    for _ <- 1..3 do
      Index.repair(i)
      assert_receive {:reported, {:ok, %{reads: 0}}}, @index_ms
      refute_received :checked
    end

    Agent.update(auth, fn _ -> :expired end)
    Index.repair(i)
    assert_receive {:asked, checker}, @index_ms
    # Work the Index began under the changed sign-in would have ended before
    # this check began, so its messages would be here by now.
    refute_received :scanned
    refute_received {:reported, _}
    send(checker, :answer)
    assert_receive {:reported, {:error, :signed_out}}, @index_ms
    # A sign-out takes no session away: the watch goes on, with a full scan
    # of its own once the check has answered.
    assert_receive :scanned, @index_ms
    assert %{{"home", "main", "claude"} => _} = Index.status(i)
    assert {:ok, %{title: "Owner session"}} = call(c.store, {:open, c.s, c.entry.task_id})
  end

  # A sign-in that changes while the CLI answers for the one before it is
  # that check's to miss, so the source keeps the mark it was asked under.
  test "a sign-in that changes while its check runs is checked again", c do
    {stamp, mark} = settable(:work)
    test = self()

    check = fn ->
      send(test, {:asked, mark.(), self()})
      receive do: (:answer -> %{ready: true, account_id: "work"})
    end

    restore(c, check, mark)
    assert_receive {:asked, :work, first}, @index_ms
    Agent.update(stamp, fn _ -> :home end)
    send(first, :answer)
    assert_receive {:asked, :home, second}, @index_ms
    refute_received :scanned
    send(second, :answer)
    assert_receive :scanned, @index_ms
    assert_receive {:reported, {:ok, _}}, @index_ms
    refute_received {:asked, _, _}
  end

  # A CLI whose own check rewrites its sign-in file changes the mark every
  # time: it is checked again a bounded number of times, then goes on.
  test "a check that rewrites the sign-in file itself is not repeated without end", c do
    {stamp, mark} = settable(0)

    check = fn ->
      Agent.update(stamp, &(&1 + 1))
      %{ready: true, account_id: "work"}
    end

    restore(c, check, mark)
    assert_receive :scanned, @index_ms
    assert_receive {:reported, {:ok, _}}, @index_ms
    assert Agent.get(stamp, & &1) == 4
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
       check: fn "claude", _opts ->
         send(test, :checked)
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

  # A value the test changes and the Index reads, with the function that reads it.
  defp settable(value) do
    agent = start_supervised!({Agent, fn -> value end}, id: make_ref())
    {agent, fn -> Agent.get(agent, & &1) end}
  end

  defp answer(read) do
    case read.() do
      :crash -> exit(:shutdown)
      answer -> answer
    end
  end

  defp listed(c) do
    assert {:ok, %{rows: rows}} = call(c.store, {:list, c.s, %{}})
    Enum.map(rows, &{&1.task_id, &1.restricted})
  end

  # The recaps this computer still asks for, and when.
  defp owed(c) do
    {:ok, conn} = Sqlite3.open(:sys.get_state(c.store).path, mode: :readonly)

    try do
      {:ok, rows} = StoreSql.query_all(conn, "SELECT task_id,due FROM coding_recaps", [])
      rows
    after
      :ok = Sqlite3.close(conn)
    end
  end

  defp call(store, op), do: MachineStore.operation({:catalog, op}, server: store)
end
