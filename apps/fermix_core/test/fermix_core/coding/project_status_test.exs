defmodule FermixCore.Coding.ProjectStatusTest do
  # What the home keeps of a project: its sessions' recaps, from the computer's
  # store to the project's page, and what the owner's switch does to them.
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Home.Status
  alias FermixCore.Coding.Home.Sync
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodeProjects
  import FermixTestSupport.CodingDriver, only: [request: 3]

  setup do
    c = CodeProjects.start!()
    registry = :"status_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    c = put_in(c.opts[:registry], registry)
    %{c | s: %{c.s | opts: c.opts}}
  end

  defp page(c, more \\ %{}) do
    assert {:ok, page} = CodeProjects.call(c, "status", more)
    page
  end

  defp rows(c) do
    assert {:ok, %{"projects" => [row]}} = Service.call(c.s, request(c.s, "projects", %{}))
    row
  end

  defp revision(c), do: rows(c)["revision"]

  test "a project's page shows each session with its recap, the last used first", c do
    first =
      CodeProjects.recap(c, 1, "The pears are counted.",
        title: "Count the pears",
        next_step: "Weigh them.",
        branch: "pears"
      )

    second = CodeProjects.recap(c, 40, "The crates are named.", outcome: "failed")

    assert %{"label" => "Checkout", "recaps" => true, "next_cursor" => nil} = page = page(c)

    assert [newest, oldest] = page["sessions"]
    assert newest["task_id"] == second and newest["outcome"] == "failed"

    assert oldest == %{
             "agent" => "codex",
             "branch" => "pears",
             "computer" => "VM",
             "executor_id" => c.s.executor_id,
             "outcome" => "completed",
             "outdated" => false,
             "recap" => %{
               "text" => "The pears are counted.",
               "next_step" => "Weigh them.",
               "at" => c.now + 302
             },
             "task_id" => first,
             "title" => "Count the pears",
             "state" => "idle",
             "used_at" => c.now + 1
           }

    assert %{"sessions" => [^newest], "next_cursor" => place} = page(c, %{"limit" => 1})
    assert %{"sessions" => [^oldest], "next_cursor" => nil} = page(c, %{"cursor" => place})
    assert {:error, :stale_page} = CodeProjects.call(c, "status", %{"cursor" => "bm90LWE"})
  end

  # The first question of a new session is what the owner has to know of most.
  test "a session is on the page from its first turn, at work, then waiting for the owner", c do
    r = CodeProjects.turn!(c, "pears", "Count the pears")
    machine = &MachineStore.operation(&1, server: c.store)
    assert {:ok, _} = Sync.flush(c.s, server: c.s.repo)

    assert [%{"task_id" => "pears", "state" => "working"} = row] = page(c)["sessions"]
    assert %{"title" => "Count the pears", "outcome" => nil, "recap" => nil} = row

    asked = {:question, "q1", "digest", "worker"}
    assert {:ok, _} = machine.({:turn, {:transition, r, asked}})
    assert [%{"state" => "needs_answer"}] = page(c)["sessions"]

    assert {:ok, _} = machine.({:turn, {:transition, r, {:resolve, "q1"}}})
    assert {:ok, :reaped} = machine.({:reaped, r.thread_id, r.generation, "worker", 123})
    assert {:ok, _} = machine.({:turn, {:settle, r, "completed", :release}})
    assert {:ok, _} = Sync.flush(c.s, server: c.s.repo)
    assert [%{"state" => "idle", "outcome" => "completed"}] = page(c)["sessions"]
  end

  test "a session that worked again keeps its recap, out of date until the next one", c do
    task = CodeProjects.recap(c, 1, "The pears are counted.")
    :ok = CodeProjects.observe(c, 1, "Count the plums", c.now + 900)
    assert {:ok, _} = Sync.flush(c.s, server: c.s.repo)

    assert [%{"task_id" => ^task, "outdated" => true, "used_at" => at} = row] =
             page(c)["sessions"]

    assert at == c.now + 900 and row["title"] == "Count the plums"
    assert row["recap"]["text"] == "The pears are counted."
  end

  test "a session gone from the list takes its recap with it", c do
    task = CodeProjects.recap(c, 1, "The pears are counted.")
    kept = CodeProjects.recap(c, 2, "The crates are named.")

    assert {:ok, row} = Service.call(c.s, request(c.s, "details", %{"task_id" => task}))
    gone = %{"task_id" => task, "expected_rev" => row["revision"]}
    assert {:ok, _} = Service.call(c.s, request(c.s, "forget", gone))
    assert {:ok, _} = Sync.flush(c.s, server: c.s.repo)

    assert [%{"task_id" => ^kept}] = page(c)["sessions"]
  end

  test "switched off, a project keeps no recap and takes none that is still on its way", c do
    CodeProjects.recap(c, 1, "The pears are counted.")
    :ok = CodeProjects.observe(c, 2)
    CodeProjects.at(c, 303)
    assert {:ok, [job]} = CodeProjects.recaps(c, {:claim, 5})

    off = %{"on" => false, "expected_rev" => revision(c)}
    assert {:ok, %{"revision" => next}} = CodeProjects.call(c, "recaps", off)
    assert %{"recaps" => false, "sessions" => [], "revision" => ^next} = page(c)
    assert {:error, {:stale_revision, ^next}} = CodeProjects.call(c, "recaps", off)

    # The computer has not heard of it yet, so its session's answer still comes.
    answer = %{text: "The crates are named.", next_step: nil, branch: nil, outcome: "completed"}
    assert {:ok, :told} = CodeProjects.recaps(c, {:answered, job, answer})
    assert {:ok, _} = Sync.flush(c.s, server: c.s.repo)
    assert page(c)["sessions"] == []

    # Once it has, it owes none.
    assert :ok = Sync.keep(c.s)
    :ok = CodeProjects.observe(c, 3)
    CodeProjects.at(c, 900)
    assert {:ok, []} = CodeProjects.recaps(c, {:claim, 5})

    # Back on, only what works from then on is asked.
    on = %{"on" => true, "expected_rev" => next}
    assert {:ok, _} = CodeProjects.call(c, "recaps", on)
    assert :ok = Sync.keep(c.s)
    assert {:ok, []} = CodeProjects.recaps(c, {:claim, 5})
    CodeProjects.recap(c, 1000, "The plums are weighed.")
    assert [%{"recap" => %{"text" => "The plums are weighed."}}] = page(c)["sessions"]
  end

  test "the apps hear that a page changed, and the projects say so where they are listed", c do
    topic = {:index, c.s.home, c.s.owner}
    {:ok, _} = Registry.register(c.opts[:registry], topic, :desktop)
    executor = c.s.executor_id
    before = rows(c)
    assert before["recaps"] == true

    CodeProjects.recap(c, 1, "The pears are counted.")
    assert_received {:coding_project, ^executor}

    off = %{"on" => false, "expected_rev" => before["revision"]}
    assert {:ok, _} = CodeProjects.call(c, "recaps", off)
    assert_received {:coding_refresh, ^executor}
    assert rows(c)["recaps"] == false
  end

  test "a computer that is away leaves its sessions as they were told", c do
    CodeProjects.recap(c, 1, "The pears are counted.")
    away = %{executor_id: "gone", computer: nil}
    who = %{home: c.s.home, owner: c.s.owner}

    # Its binding is another epoch's, so nobody answers for it.
    stale = Keyword.put(c.opts, :epoch, 2)
    assert {:ok, %{sessions: [row]}} = Status.project(who, c.project, nil, 5, stale)
    assert row.computer == away.computer and row.state == nil
    assert row.title == "Delay the rollout." and row.text == "The pears are counted."
  end

  test "a project nobody has is refused, and one of another owner is nobody's", c do
    assert {:error, :project_unavailable} =
             CodeProjects.call(%{c | project: "none"}, "status")

    who = %{home: c.s.home, owner: "guest"}
    assert {:error, :project_unavailable} = Status.project(who, c.project, nil, 5, c.opts)
    assert {:ok, %{projects: []}} = Status.projects(who, c.opts)
  end

  test "a change with a shape that is no recap is refused whole", c do
    CodeProjects.recap(c, 1, "The pears are counted.")
    :ok = CodeProjects.observe(c, 1, "Again", c.now + 900)
    pending = {:journal, {:pending, c.s.home}}
    assert {:ok, [event]} = MachineStore.operation(pending, server: c.store)

    for bad <- [%{event | recap: "[]"}, %{event | recap: nil}, %{event | outcome: "fine"}] do
      change = {:change, c.s.executor_id, bad, nil}
      assert {:error, _} = Repo.coding(change, server: c.s.repo)
    end

    assert [%{"outdated" => false}] = page(c)["sessions"]
  end
end
