defmodule FermixChannels.Mobile.PushResumeTest do
  # NOTIFY_ON_ACKNOWLEDGEMENT §3.4 and tests 17 to 19: a row's push task lives
  # in memory, so when the phone channel starts it looks once at each profile
  # and starts the usual task for the newest row a push could be for, above
  # the push cursor and the read frontier and younger than a day. It starts
  # nothing that lives, so under the subtree's rest_for_one it runs again
  # exactly when the push tasks' own supervisor restarted.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixChannels.Channels.Mobile
  alias FermixChannels.Mobile.PushResume
  alias FermixCore.Companion.Timeline
  alias FermixCore.Memory.Repo

  # Answers from the test process's own dictionary: the check runs in its
  # caller, here the test.
  defmodule Store do
    def profiles(_limit, _opts), do: Process.get({__MODULE__, :profiles})

    def push_resume_row(profile, _opts),
      do: Map.fetch!(Process.get({__MODULE__, :rows}), profile)
  end

  # The same answer in any process, for the check a supervisor runs.
  defmodule ConstantStore do
    def profiles(_limit, _opts), do: {:ok, ["main"]}
    def push_resume_row("main", _opts), do: {:ok, 5}
  end

  # A Repo that is down or late exits its caller.
  defmodule ExitingStore do
    def profiles(_limit, _opts), do: exit({:noproc, {GenServer, :call, [FermixCore.Memory.Repo]}})
    def push_resume_row(_profile, _opts), do: exit(:timeout)
  end

  defmodule RefusingStore do
    def profiles(_limit, _opts), do: raise("phones are not served, so nothing was to be read")
    def push_resume_row(_profile, _opts), do: raise("nothing was to be read")
  end

  test "starts one push task for each profile's row to resume, then ignores" do
    Process.put({Store, :profiles}, {:ok, ["main", "quiet", "work"]})
    Process.put({Store, :rows}, %{"main" => {:ok, 12}, "quiet" => {:ok, nil}, "work" => {:ok, 3}})

    assert :ignore = PushResume.start_link(resume_opts(Store))
    assert_received {:resumed, "main", 12, opts}
    assert opts[:store] == Store
    assert_received {:resumed, "work", 3, _opts}
    refute_received {:resumed, "quiet", _seq, _opts}
  end

  # Bounded: at most 64 profiles are looked at, more than any home has (one,
  # main); a home past them is told in the log, never cut in silence.
  test "past 64 profiles the check says it cut, and looks at the first 64" do
    profiles = for n <- 1..65, do: "p#{String.pad_leading("#{n}", 2, "0")}"
    Process.put({Store, :profiles}, {:ok, profiles})
    Process.put({Store, :rows}, Map.new(profiles, &{&1, {:ok, 1}}))

    log = capture_log(fn -> assert :ignore = PushResume.start_link(resume_opts(Store)) end)
    assert log =~ "more than 64 profiles; the first 64 by name were looked at"
    assert length(resumed()) == 64
    refute_received {:resumed, "p65", _seq, _opts}
  end

  test "starts nothing while phones are not served" do
    opts = Keyword.put(resume_opts(RefusingStore), :serving, fn -> false end)
    assert :ignore = PushResume.start_link(opts)
    refute_received {:resumed, _profile, _seq, _opts}
  end

  test "a read that fails is logged, and the other profiles still resume" do
    Process.put({Store, :profiles}, {:ok, ["main", "work"]})
    Process.put({Store, :rows}, %{"main" => {:error, :repo_busy}, "work" => {:ok, 3}})

    log = capture_log(fn -> assert :ignore = PushResume.start_link(resume_opts(Store)) end)
    assert log =~ "could not read the row to resume for main: :repo_busy"
    assert_received {:resumed, "work", 3, _opts}

    Process.put({Store, :profiles}, {:error, :repo_down})
    log = capture_log(fn -> assert :ignore = PushResume.start_link(resume_opts(Store)) end)
    assert log =~ "could not list the profiles: :repo_down"
    refute_received {:resumed, _profile, _seq, _opts}
  end

  test "a store that cannot answer is logged, and the subtree starts all the same" do
    log =
      capture_log(fn -> assert :ignore = PushResume.start_link(resume_opts(ExitingStore)) end)

    assert log =~ "could not list the profiles: {:store_exit, {:noproc"
    refute_received {:resumed, _profile, _seq, _opts}
  end

  test "a resumed task moves the cursor, so a second check starts nothing" do
    store_opts = start_repo()

    assert {:ok, _row} =
             Timeline.append("main", %{role: "assistant", content: "done"}, store_opts)

    test_pid = self()

    schedule = fn profile, seq, opts ->
      Mobile.schedule_push(
        profile,
        seq,
        opts ++
          [
            push: fn ^profile, ^seq, preview ->
              send(test_pid, {:pushed, profile, seq, preview})
              {:ok, %{status: :sent, sent: 1}}
            end,
            push_launcher: fn task -> task.() end
          ]
      )
    end

    opts = [store: Timeline, store_opts: store_opts, schedule_push: schedule]
    assert :ignore = PushResume.start_link(opts)
    assert_received {:pushed, "main", 1, "done"}
    assert {:ok, 1} = Timeline.push_cursor("main", store_opts)

    assert :ignore = PushResume.start_link(opts)
    refute_received {:pushed, _profile, _seq, _preview}
  end

  test "under rest_for_one it runs again when the push tasks restart, and not otherwise" do
    suffix = System.unique_integer([:positive])
    tasks = :"push_resume_tasks_#{suffix}"
    later = :"push_resume_later_#{suffix}"

    children = [
      {Task.Supervisor, name: tasks},
      {PushResume, resume_opts(ConstantStore)},
      %{id: later, start: {Agent, :start_link, [fn -> :later end, [name: later]]}}
    ]

    supervisor =
      start_supervised!(%{
        id: :resume_tree,
        start: {Supervisor, :start_link, [children, [strategy: :rest_for_one]]},
        type: :supervisor
      })

    assert_receive {:resumed, "main", 5, _opts}

    old = Process.whereis(later)
    Process.exit(old, :kill)
    wait_replaced(later, old)
    assert [_resume, _tasks, _later] = Supervisor.which_children(supervisor)
    refute_received {:resumed, _profile, _seq, _opts}

    tasks |> Process.whereis() |> Process.exit(:kill)
    assert_receive {:resumed, "main", 5, _opts}
  end

  defp resumed(seen \\ []) do
    receive do
      {:resumed, profile, _seq, _opts} -> resumed([profile | seen])
    after
      0 -> seen
    end
  end

  defp resume_opts(store) do
    test_pid = self()

    [
      store: store,
      store_opts: [],
      schedule_push: fn profile, seq, opts ->
        send(test_pid, {:resumed, profile, seq, opts})
        :ok
      end
    ]
  end

  # Bounded: 200 looks, 10 ms apart, the suite's 2 s arrival bound.
  defp wait_replaced(name, old, tries \\ 200)
  defp wait_replaced(name, _old, 0), do: flunk("#{name} was never started again")

  defp wait_replaced(name, old, tries) do
    case Process.whereis(name) do
      pid when is_pid(pid) and pid != old ->
        :ok

      _gone_or_old ->
        Process.sleep(10)
        wait_replaced(name, old, tries - 1)
    end
  end

  defp start_repo do
    unique = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "fermix-push-resume-#{unique}.db")
    repo = :"push_resume_repo_#{unique}"

    start_supervised!({Repo, name: repo, enabled: true, database_path: db_path})

    on_exit(fn ->
      Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], &FermixTestSupport.SafeRm.rm/1)
    end)

    [repo: repo, agent_id: "agent-a", owner_id: "owner-a"]
  end
end
