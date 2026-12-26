defmodule FermixCore.Coding.ProjectStatusTest do
  # What the home keeps of a project: its sessions' recaps and what they
  # settled, from the computer's store to `Coding.Home.Status`, and what the
  # owner's switch does to them.
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Home.Status
  alias FermixCore.Coding.Home.Sync
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodeProjects
  alias FermixTestSupport.CodingDriver
  import FermixTestSupport.CodingDriver, only: [request: 3]

  setup do
    c = CodeProjects.start!()
    registry = :"status_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    c = put_in(c.opts[:registry], registry)
    %{c | s: %{c.s | opts: c.opts}}
  end

  defp who(c), do: Map.take(c.s, [:home, :owner])

  defp sessions(c) do
    assert {:ok, %{sessions: sessions}} = CodeProjects.sessions(c)
    sessions
  end

  defp settled(c, session, from \\ nil, limit \\ 200) do
    assert {:ok, page} = Status.settled(who(c), session, from, limit, c.opts)
    page
  end

  defp texts(lines), do: Enum.map(lines, & &1.text)

  defp rows(c) do
    assert {:ok, %{"projects" => [row]}} = Service.call(c.s, request(c.s, "projects", %{}))
    row
  end

  defp switch(c, on) do
    change = %{"on" => on, "expected_rev" => rows(c)["revision"]}
    assert {:ok, %{"revision" => _}} = CodeProjects.call(c, "recaps", change)
  end

  test "a project has each session with its recap, the last used first", c do
    first =
      CodeProjects.recap(c, 1, "The pears are counted.",
        title: "Count the pears",
        next_step: "Weigh them.",
        branch: "pears"
      )

    second = CodeProjects.recap(c, 40, "The crates are named.", outcome: "failed")

    assert {:ok, %{label: "Checkout", recaps: true, more: false} = page} =
             CodeProjects.sessions(c)

    assert [%{task_id: ^second, outcome: "failed"} = newest, oldest] = page.sessions

    assert oldest == %{
             agent: "codex",
             branch: "pears",
             computer: "VM",
             executor_id: c.s.executor_id,
             outcome: "completed",
             outdated: false,
             text: "The pears are counted.",
             next_step: "Weigh them.",
             made_at: c.now + 302,
             settled: [],
             settled_total: 0,
             task_id: first,
             title: "Count the pears",
             state: "idle",
             turn_at: c.now + 1,
             place: [c.now + 1, c.s.executor_id, first]
           }

    assert {:ok, %{sessions: [^newest], more: true}} = CodeProjects.sessions(c, nil, 1)

    assert {:ok, %{sessions: [^oldest], more: false}} =
             CodeProjects.sessions(c, newest.place, 1)
  end

  # The first question of a new session is what the owner has to know of most.
  test "a session is there from its first turn, at work, then waiting for the owner", c do
    r = CodeProjects.turn!(c, "pears", "Count the pears")
    machine = &MachineStore.operation(&1, server: c.store)
    assert {:ok, _} = Sync.flush(c.s, server: c.s.repo)

    assert [%{task_id: "pears", state: "working"} = row] = sessions(c)
    assert %{title: "Count the pears", outcome: nil, text: nil} = row

    asked = {:question, "q1", "digest", "worker"}
    assert {:ok, _} = machine.({:turn, {:transition, r, asked}})
    assert [%{state: "needs_answer"}] = sessions(c)

    assert {:ok, _} = machine.({:turn, {:transition, r, {:resolve, "q1"}}})
    assert {:ok, :reaped} = machine.({:reaped, r.thread_id, r.generation, "worker", 123})
    assert {:ok, _} = machine.({:turn, {:settle, r, "completed", :release}})
    assert {:ok, _} = Sync.flush(c.s, server: c.s.repo)
    assert [%{state: "idle", outcome: "completed"}] = sessions(c)
  end

  test "a session that worked again keeps its recap, out of date until the next one", c do
    task = CodeProjects.recap(c, 1, "The pears are counted.", settled: ["They weigh 12 kilos."])
    :ok = CodeProjects.observe(c, 1, "Count the plums", c.now + 900)
    assert {:ok, _} = Sync.flush(c.s, server: c.s.repo)

    assert [%{task_id: ^task, outdated: true, turn_at: at} = row] = sessions(c)
    assert at == c.now + 900 and row.title == "Count the plums"
    assert row.text == "The pears are counted."
    assert texts(row.settled) == ["They weigh 12 kilos."]
  end

  # The recap is written anew each time. What it settled stays.
  test "the next recap takes the place of the last, and its settled lines are added", c do
    CodeProjects.recap(c, 1, "Counting.", settled: ["Orla counts.", "Teo weighs."])
    lines = for n <- 1..5, do: "Crate #{n} is full."
    CodeProjects.recap(c, 1, "Counted.", at: 1_000, settled: ["teo weighs"] ++ lines)

    assert [%{text: "Counted.", settled: shown, settled_total: 7} = session] = sessions(c)
    # The newest five stand with it, and the rest are one question away.
    assert texts(shown) == Enum.reverse(lines)

    assert %{total: 7, gone: 0, more: false, settled: all} = settled(c, session)
    assert texts(all) == Enum.reverse(lines) ++ ["Teo weighs.", "Orla counts."]
    assert %{at: first} = List.last(all)
    assert first == c.now + 302 and hd(all).at == c.now + 1_301

    assert %{settled: [newest, next], more: true} = settled(c, session, nil, 2)
    assert %{settled: rest, more: false} = settled(c, session, next.line)
    assert [newest, next | rest] == all
  end

  # Only a session that ran away brings so many; its count still tells of them.
  test "past the most lines kept of one session the oldest go, and are counted", c do
    for n <- 1..6 do
      lines = for i <- 1..1_000, do: "Crate #{n}-#{i}"
      CodeProjects.recap(c, 1, "Round #{n}.", at: n * 1_000, settled: lines)
    end

    assert [%{settled_total: 6_000} = session] = sessions(c)
    assert %{total: 6_000, gone: 1_000, settled: [newest | _]} = settled(c, session)
    assert newest.text == "Crate 6-1000"
    assert %{settled: [oldest], more: false} = settled(c, session, newest.line - 4_998)
    assert oldest.text == "Crate 2-1"
  end

  test "a session gone from the list takes its recap and what it settled with it", c do
    task = CodeProjects.recap(c, 1, "The pears are counted.", settled: ["They weigh 12 kilos."])
    kept = CodeProjects.recap(c, 2, "The crates are named.")
    session = Enum.find(sessions(c), &(&1.task_id == task))

    assert {:ok, row} = Service.call(c.s, request(c.s, "details", %{"task_id" => task}))
    gone = %{"task_id" => task, "expected_rev" => row["revision"]}
    assert {:ok, _} = Service.call(c.s, request(c.s, "forget", gone))
    assert {:ok, _} = Sync.flush(c.s, server: c.s.repo)

    assert [%{task_id: ^kept}] = sessions(c)
    assert {:error, :not_found} = Status.settled(who(c), session, nil, 200, c.opts)
  end

  test "switched off, a project keeps no recap and no line, and takes in none on its way", c do
    CodeProjects.recap(c, 1, "The pears are counted.", settled: ["They weigh 12 kilos."])
    [session] = sessions(c)
    :ok = CodeProjects.observe(c, 2)
    CodeProjects.at(c, 303)
    assert {:ok, [job]} = CodeProjects.recaps(c, {:claim, 5})

    before = rows(c)
    switch(c, false)
    assert {:ok, %{recaps: false, sessions: []}} = CodeProjects.sessions(c)
    assert {:error, :not_found} = Status.settled(who(c), session, nil, 200, c.opts)
    stale = %{"on" => false, "expected_rev" => before["revision"]}
    assert {:error, {:stale_revision, _}} = CodeProjects.call(c, "recaps", stale)

    # The computer has not heard of it yet, so its session's answer still comes.
    answered(c, job, "The crates are named.")
    assert {:ok, _} = Sync.flush(c.s, server: c.s.repo)
    assert sessions(c) == []

    # Once it has, it owes none.
    assert :ok = Sync.keep(c.s)
    :ok = CodeProjects.observe(c, 3)
    CodeProjects.at(c, 900)
    assert {:ok, []} = CodeProjects.recaps(c, {:claim, 5})

    # Back on, only what works from then on is asked, with nothing of before.
    switch(c, true)
    assert :ok = Sync.keep(c.s)
    assert {:ok, []} = CodeProjects.recaps(c, {:claim, 5})
    CodeProjects.recap(c, 1, "The plums are weighed.", at: 1_000, settled: ["They weigh 9."])
    assert [%{text: "The plums are weighed.", settled_total: 1} = session] = sessions(c)
    assert ["They weigh 9."] = c |> settled(session) |> Map.fetch!(:settled) |> texts()
  end

  # Its computer was away while the owner switched them off and on again, and
  # brings what it had kept for the home, then is told of the switch.
  test "a recap from before the switch is not taken in after it", c do
    CodeProjects.recap(c, 1, "The pears are counted.", settled: ["They weigh 12 kilos."])
    :ok = CodeProjects.observe(c, 1, "Count the pears", c.now + 900)
    CodeProjects.at(c, 1_201)
    assert {:ok, [job]} = CodeProjects.recaps(c, {:claim, 5})
    answered(c, job, "The pears are weighed.")

    switch(c, false)
    switch(c, true)
    assert {:ok, _} = Sync.flush(c.s, server: c.s.repo)
    assert sessions(c) == []

    assert :ok = Sync.keep(c.s)
    CodeProjects.recap(c, 1, "Counted again.", at: 2_000)
    assert [%{text: "Counted again.", settled_total: 0}] = sessions(c)
  end

  # The home drops a computer's recaps with its last folder. A computer that
  # hears of the folder only once it is back would hold its lines for kept.
  test "a folder taken off its project and put back starts with nothing of before", c do
    CodeProjects.recap(c, 1, "The pears are counted.", settled: ["They weigh 12 kilos."])
    :ok = CodeProjects.observe(c, 1, "Count the pears", c.now + 900)
    CodeProjects.at(c, 1_201)
    assert {:ok, [late]} = CodeProjects.recaps(c, {:claim, 5})

    folder = %{"folder_id" => c.folder}
    off = Map.put(folder, "expected_rev", rows(c)["revision"])
    assert {:ok, %{"revision" => rev}} = CodeProjects.call(c, "detach", off)
    back = Map.merge(folder, %{"expected_rev" => rev, "default" => false})
    assert {:ok, _} = CodeProjects.call(c, "attach", back)
    assert sessions(c) == []

    # What it had on its way is of before as well.
    answered(c, late, "The pears are weighed.")
    assert {:ok, _} = Sync.flush(c.s, server: c.s.repo)
    assert sessions(c) == []

    assert :ok = Sync.keep(c.s)
    :ok = CodeProjects.observe(c, 1, "Count the pears", c.now + 2_000)
    CodeProjects.at(c, 2_301)
    assert {:ok, [%{last: nil} = job]} = CodeProjects.recaps(c, {:claim, 5})
    answered(c, job, "They weigh 12 kilos.")
    assert {:ok, _} = Sync.flush(c.s, server: c.s.repo)
    assert [%{settled_total: 1} = session] = sessions(c)
    assert ["They weigh 12 kilos."] = c |> settled(session) |> Map.fetch!(:settled) |> texts()
  end

  # A question of a shape the home does not know must not take its store down.
  test "a place past every line is refused by the home's store", c do
    CodeProjects.recap(c, 1, "The pears are counted.", settled: ["They weigh 12 kilos."])
    [s] = sessions(c)
    ask = {:recaps, {:settled, who(c), s.executor_id, s.task_id, Integer.pow(10, 26), 5}}
    assert {:error, :invalid_recap} = Repo.coding(ask, server: c.s.repo)
    assert [_] = sessions(c)
  end

  # What waits for a computer that was away goes in pages its link can carry.
  test "a page of what waits is bounded by its bytes, and every change still goes home", c do
    assert :ok = Sync.keep(c.s)
    for n <- 1..40, do: :ok = CodeProjects.observe(c, n)
    CodeProjects.at(c, 600)
    text = String.duplicate(~s(a "pear" ), 3_200)

    for _ <- 1..4 do
      assert {:ok, jobs} = CodeProjects.recaps(c, {:claim, 10})
      for job <- jobs, do: answered(c, job, text)
    end

    projects = Map.new(c.projects, &{&1.project, 0})
    watch = %{"after_seq" => 0, "recaps" => projects}
    linked = %{c.s | opts: CodingDriver.listening() ++ c.s.opts}
    assert {:ok, %{events: [_ | _], more: true} = answer} = Executor.Sync.watch(linked, watch)
    assert byte_size(Jason.encode!(answer)) < Protocol.line_bytes()
    assert {:ok, true} = Sync.waiting?(c.s)

    rounds =
      Enum.reduce_while(1..50, 0, fn _, n ->
        assert {:ok, sent} = Sync.flush(c.s, server: c.s.repo)
        if sent == 0, do: {:halt, n}, else: {:cont, n + 1}
      end)

    assert rounds > 1
    assert {:ok, false} = Sync.waiting?(c.s)
    assert {:ok, %{projects: [%{sessions: 40}]}} = Status.projects(who(c), nil, 5, {0, 5}, c.opts)
  end

  defp answered(c, job, text) do
    answer = %{text: text, next_step: nil, settled: [text], branch: nil, outcome: "completed"}
    assert {:ok, :told} = CodeProjects.recaps(c, {:answered, job, answer})
  end

  test "the owner's devices hear of the switch where the projects are listed", c do
    {:ok, _} = Registry.register(c.opts[:registry], {:index, c.s.home, c.s.owner}, :desktop)
    executor = c.s.executor_id
    assert rows(c)["recaps"] == true
    switch(c, false)
    assert_received {:coding_refresh, ^executor}
    assert rows(c)["recaps"] == false
  end

  test "a computer that is away leaves its sessions as they were told", c do
    CodeProjects.recap(c, 1, "The pears are counted.")

    # Its binding is another epoch's, so nobody answers for it.
    stale = Keyword.put(c.opts, :epoch, 2)
    assert {:ok, %{sessions: [row]}} = Status.project(who(c), c.project, nil, 5, stale)
    assert row.computer == nil and row.state == nil
    assert row.title == "Delay the rollout." and row.text == "The pears are counted."
  end

  test "a project nobody has is refused, and one of another owner is nobody's", c do
    CodeProjects.recap(c, 1, "The pears are counted.")
    assert {:error, :project_unavailable} = CodeProjects.sessions(%{c | project: "none"})

    guest = %{home: c.s.home, owner: "guest"}
    assert {:error, :project_unavailable} = Status.project(guest, c.project, nil, 5, c.opts)
    assert {:ok, %{projects: []}} = Status.projects(guest, nil, 5, {0, 5}, c.opts)
    assert {:ok, %{sessions: []}} = Status.starting(guest, "", 5, c.opts)
    assert {:error, :not_found} = Status.settled(guest, hd(sessions(c)), nil, 5, c.opts)
  end

  test "a change with a shape that is no recap is refused whole", c do
    CodeProjects.recap(c, 1, "The pears are counted.")
    :ok = CodeProjects.observe(c, 1, "Again", c.now + 900)
    pending = {:journal, {:pending, c.s.home}}
    assert {:ok, [event]} = MachineStore.operation(pending, server: c.store)
    lines = event.recap |> Jason.decode!() |> Map.merge(answer_with([""])) |> Jason.encode!()

    for bad <- [
          %{event | recap: "[]"},
          %{event | recap: nil},
          %{event | recap: lines},
          %{event | outcome: "fine"}
        ] do
      change = {:change, c.s.executor_id, bad, nil}
      assert {:error, _} = Repo.coding(change, server: c.s.repo)
    end

    assert [%{outdated: false}] = sessions(c)
  end

  # A line that says nothing is none.
  defp answer_with(settled),
    do: %{"text" => "Again.", "made_at" => 1, "covers" => 1, "settled" => settled}
end
