defmodule FermixCore.Coding.RecapStoreTest do
  # What this computer keeps of the recaps it owes: which sessions, when
  # each is asked, and what its home is told. The asking itself is
  # `RecapsTest`.
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Recap
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  @home "home-a"
  @start 1_800_000_000
  @quiet 240
  @retry 300
  # How long an ask may take, and how long a session that ran out of it rests.
  @asking 900
  @rest 21_600
  @answer %{
    text: "The pears are counted.",
    next_step: nil,
    settled: [],
    outcome: "completed",
    branch: "main"
  }

  setup do
    clock = start_supervised!({Agent, fn -> @start end})
    store = CodingStore.start!(clock: fn -> Agent.get(clock, & &1) end)

    source = %{
      home: @home,
      owner: "owner",
      vendor: "codex",
      account_id: "a",
      generation: "p"
    }

    c = %{clock: clock, store: store, source: source}
    assert {:ok, :active} = catalog(c, {:activate, source})
    assert {:ok, _} = catalog(c, {:folders, source, [folder("orchard"), folder("cellar")]})
    assert {:ok, :approved} = catalog(c, {:grant, source, "orchard", 1})
    assert {:ok, :kept} = keep(c, ["orchard-project"])
    c
  end

  defp folder(name), do: %{folder_id: name, project_id: name <> "-project", cwd: "/work/" <> name}

  defp catalog(c, op), do: MachineStore.operation({:catalog, op}, server: c.store)
  defp recaps(c, op), do: MachineStore.operation({:recaps, op}, server: c.store)
  # The home names each project with how often it dropped this computer's recaps of it.
  defp keep(c, projects, drops \\ 1),
    do: recaps(c, {:projects, c.source, Map.new(projects, &{&1, drops})})

  defp claim(c, limit \\ 5), do: recaps(c, {:claim, limit})
  defp at(c, seconds), do: Agent.update(c.clock, fn _ -> @start + seconds end)

  # The terminal wrote session `id` at second `at`, and the look saw it then.
  defp wrote(c, id, at, attrs \\ %{}) do
    at(c, at)

    row =
      Map.merge(
        %{
          native_id: id,
          source: "cli",
          updated_at: @start + at,
          title: "Session " <> id,
          cwd: "/work/orchard",
          root: "/work/orchard",
          folder_id: "orchard",
          project_id: "orchard-project",
          model: "gpt-pear",
          source_path: "/sessions/" <> id
        },
        attrs
      )

    assert {:ok, n} = catalog(c, {:delta, c.source, [row]})
    n
  end

  defp jobs(c, second) do
    at(c, second)
    assert {:ok, jobs} = claim(c)
    jobs
  end

  defp told(c) do
    assert {:ok, events} = MachineStore.operation({:journal, {:pending, @home}}, server: c.store)
    for %{kind: "recap"} = e <- events, do: Map.put(e, :recap, Jason.decode!(e.recap))
  end

  # A turn of Fermix's own, whose times are the database's and not the test's clock.
  defp fermix_turn(c) do
    root = SafeRm.make_tmp_dir!("recap-store")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    at(c, -@start)
    assert {:ok, :kept} = keep(c, ["orchard-project", "project"])
    CodingStore.begin_turn!(c.store, @home, root)
  end

  # A terminal session's recap, due long before any time the database gives.
  defp asked_long_ago(c) do
    assert {:ok, :kept} = keep(c, [])
    at(c, -@start)
    assert {:ok, :kept} = keep(c, ["orchard-project"])
    wrote(c, "one", 10 - @start, %{updated_at: 10})
    assert [job] = jobs(c, 10 + @quiet - @start)
    job
  end

  # Fermix's own turn on the terminal session `job` is of.
  defp next_turn(c, job, action \\ "continue") do
    assert {:ok, %{thread_id: thread, revision: rev}} = catalog(c, {:open, c.source, job.task_id})
    assert {:ok, %{revision: folder}} = catalog(c, {:folder, c.source, "orchard"})

    claim = %{
      actor: "phone",
      home: @home,
      owner: "owner",
      source: :code,
      action: action,
      request_id: action,
      digest: action,
      holder: thread,
      generation: "lease",
      limit: 1,
      expected_rev: rev,
      roots: [job.root],
      cwd: job.cwd,
      folder_id: "orchard",
      folder_revision: folder,
      profile: c.source.generation,
      agent: "codex",
      task_id: job.task_id,
      turn_id: action,
      vendor_config: %{}
    }

    assert {:ok, {:new, r}} = MachineStore.operation({:turn, {:begin, claim}}, server: c.store)
    r
  end

  test "a terminal session is asked four quiet minutes after its last write", c do
    wrote(c, "one", 10)
    assert jobs(c, 10 + @quiet - 1) == []

    assert [job] = jobs(c, 10 + @quiet)

    assert %{
             agent: "codex",
             native_id: "one",
             cwd: "/work/orchard",
             model: "gpt-pear",
             source_path: "/sessions/one",
             outcome: nil
           } = job

    assert job.turn_at == @start + 10
    # One that is being asked is not asked a second time.
    assert jobs(c, 11 + @quiet) == []
  end

  test "a new write starts the wait again", c do
    wrote(c, "one", 10)
    wrote(c, "one", 200)
    assert jobs(c, 10 + @quiet) == []
    assert [%{native_id: "one"}] = jobs(c, 200 + @quiet)
  end

  # The home lists by it, and says how long ago that was.
  test "a session at work for long is told of again every five minutes, no oftener", c do
    for second <- [10, 60, 200, 290], do: wrote(c, "one", second)
    assert Enum.map(told(c), &(&1.at - @start)) == [10]
    for second <- [310, 400, 590, 1_000], do: wrote(c, "one", second)
    assert Enum.map(told(c), &(&1.at - @start)) == [10, 310, 1_000]
    assert jobs(c, 1_000 + @quiet - 1) == []
    assert [_job] = jobs(c, 1_000 + @quiet)
  end

  # Its first turn can wait for the owner long before one of its turns ends.
  test "the home hears of a session as its first turn begins, once, and asks nothing yet", c do
    r = fermix_turn(c)
    assert [%{outcome: nil, recap: facts, task_id: "task", at: began}] = told(c)
    assert facts == %{"title" => "A small task", "project_id" => "project", "drops" => 1}
    assert_in_delta began, System.os_time(:second), 60
    assert jobs(c, 0) == []

    assert {:ok, {_result, _change}} =
             MachineStore.operation({:turn, {:abandon, r}}, server: c.store)

    assert [_, %{outcome: "interrupted", recap: ^facts}] = told(c)
    # Its agent never had a session, so there is nobody to ask.
    assert jobs(c, 0) == []
  end

  # Its next turn can wait as long, and the last one ended whenever it did.
  test "the home hears of a later turn as it begins, how it ended still open", c do
    job = asked_long_ago(c)
    assert {:ok, :told} = recaps(c, {:answered, job, @answer})

    r = next_turn(c, job)

    assert [_, %{outcome: "completed", at: 10}, %{outcome: nil, at: began, recap: facts}] =
             told(c)

    assert_in_delta began, System.os_time(:second), 60
    # No answer comes with it: the home keeps the recap it has.
    assert facts == %{"title" => "Session one", "project_id" => "orchard-project", "drops" => 1}

    settle = {:turn, {:settle, r, "failed", :release}}
    assert {:ok, _change} = MachineStore.operation(settle, server: c.store)
    assert %{outcome: "failed", at: ended} = List.last(told(c))
    assert ended >= began
  end

  # It did no work, so what the session was asked last still says all there is.
  test "a turn that only shortened its session or gave its files back owes no recap, and the home hears of none",
       c do
    job = asked_long_ago(c)
    assert {:ok, :told} = recaps(c, {:answered, job, @answer})
    before = told(c)
    later = 1_000_000_000
    settle = &MachineStore.operation({:turn, {:settle, &1, &2, :release}}, server: c.store)

    for intent <- ["compact", "restore_files"] do
      assert {:ok, _change} = c |> next_turn(job, intent) |> settle.("completed")
      assert {intent, told(c)} == {intent, before}
      assert {intent, jobs(c, later)} == {intent, []}
    end

    assert {:ok, _change} = c |> next_turn(job) |> settle.("completed")
    assert length(told(c)) > length(before)
    assert [%{outcome: "completed"}] = jobs(c, later)
  end

  # It did the work that its owner asked for before.
  test "a turn that went on with its session's goal owes a recap", c do
    job = asked_long_ago(c)
    assert {:ok, :told} = recaps(c, {:answered, job, @answer})
    settle = {:turn, {:settle, next_turn(c, job, "resume_goal"), "completed", :release}}
    assert {:ok, _change} = MachineStore.operation(settle, server: c.store)
    assert [%{outcome: "completed"}] = jobs(c, 1_000_000_000)
  end

  test "an answer that comes once the next turn runs says nothing of how that one stands", c do
    job = asked_long_ago(c)
    next_turn(c, job)
    assert {:ok, :told} = recaps(c, {:answered, job, @answer})
    assert %{outcome: nil, at: began, recap: %{"covers" => 10}} = List.last(told(c))
    assert began > 10
  end

  test "an answer is told to the home, and the session is asked again only after a new turn", c do
    wrote(c, "one", 10)
    assert [%{recap: facts, at: ended, agent: "codex", outcome: nil}] = told(c)
    assert ended == @start + 10
    assert facts == %{"title" => "Session one", "project_id" => "orchard-project", "drops" => 1}

    [job] = jobs(c, 10 + @quiet)
    assert {:ok, :told} = recaps(c, {:answered, job, %{@answer | next_step: "Weigh them."}})

    assert [_, %{outcome: "completed", task_id: task, recap: recap}] = told(c)
    assert task == job.task_id

    assert recap == %{
             "title" => "Session one",
             "project_id" => "orchard-project",
             "drops" => 1,
             "branch" => "main",
             "text" => "The pears are counted.",
             "next_step" => "Weigh them.",
             "covers" => @start + 10,
             "made_at" => @start + 10 + @quiet
           }

    assert jobs(c, 90_000) == []
    wrote(c, "one", 90_001)
    assert [%{native_id: "one"}] = jobs(c, 90_001 + @quiet)
  end

  test "a recap that fails is tried once more after five minutes, then waits for a turn", c do
    wrote(c, "one", 10)
    [job] = jobs(c, 10 + @quiet)
    at(c, 400)
    assert {:ok, :retry} = recaps(c, {:failed, job})
    assert jobs(c, 400 + @retry - 1) == []
    assert [second] = jobs(c, 400 + @retry)
    assert {:ok, :given_up} = recaps(c, {:failed, second})
    assert jobs(c, 90_000) == []

    wrote(c, "one", 90_001)
    [job] = jobs(c, 90_001 + @quiet)
    assert {:ok, :retry} = recaps(c, {:failed, job})
  end

  # An engine that stops while a session is asked leaves it for the next one.
  test "an ask that never came back counts as one try", c do
    wrote(c, "one", 10)
    [_lost] = jobs(c, 10 + @quiet)
    assert jobs(c, 10 + @quiet + @asking - 1) == []
    assert [again] = jobs(c, 10 + @quiet + @asking)
    assert {:ok, :given_up} = recaps(c, {:failed, again})
  end

  # Each could have been answered, and paid for, before it was lost.
  test "asks that never come back end with the second", c do
    wrote(c, "one", 10)
    [_lost] = jobs(c, 10 + @quiet)
    [%{attempts: 2}] = jobs(c, 10 + @quiet + @asking)
    assert jobs(c, 10 + @quiet + 2 * @asking) == []
    assert jobs(c, 90_000) == []

    wrote(c, "one", 90_001)
    assert [%{attempts: 1}] = jobs(c, 90_001 + @quiet)
  end

  # An answer can take minutes: another ask beside it would be paid for twice,
  # and the older answer could be the last to come.
  test "a session is never asked twice at once, though a turn of it ends meanwhile", c do
    wrote(c, "one", 10)
    [job] = jobs(c, 10 + @quiet)
    wrote(c, "one", 320)
    assert jobs(c, 320 + @quiet) == []
    assert jobs(c, 10 + @quiet + @asking - 1) == []
    assert {:ok, :told} = recaps(c, {:answered, job, @answer})
    assert [%{turn_at: turn, attempts: 1}] = jobs(c, 10 + @quiet + @asking - 1)
    assert turn == @start + 320
  end

  test "a second try is not given up while it is still asked", c do
    wrote(c, "one", 10)
    [job] = jobs(c, 10 + @quiet)
    at(c, 400)
    assert {:ok, :retry} = recaps(c, {:failed, job})
    [second] = jobs(c, 400 + @retry)
    assert jobs(c, 400 + @retry + @asking - 1) == []
    assert {:ok, :given_up} = recaps(c, {:failed, second})
  end

  # Whatever made it run out of time is likely still there, and each ask is paid for.
  test "a session that ran out of time rests, whatever turns it has meanwhile", c do
    wrote(c, "one", 10)
    [job] = jobs(c, 10 + @quiet)
    at(c, 850)
    assert {:ok, :retry} = recaps(c, {:timed_out, job})
    for at <- [1_000, 9_000, 20_000], do: wrote(c, "one", at)
    assert jobs(c, 850 + @rest - 1) == []
    assert [%{attempts: 1, turn_at: turn} = job] = jobs(c, 850 + @rest)
    assert turn == @start + 20_000
    assert {:ok, :told} = recaps(c, {:answered, job, @answer})

    wrote(c, "one", 30_000)
    assert [_] = jobs(c, 30_000 + @quiet)
  end

  test "one left alone after it ran out of time is asked once more, then waits for a turn", c do
    wrote(c, "one", 10)
    [job] = jobs(c, 10 + @quiet)
    at(c, 850)
    assert {:ok, :retry} = recaps(c, {:timed_out, job})
    assert [%{attempts: 2} = second] = jobs(c, 850 + @rest)
    at(c, 23_000)
    assert {:ok, :given_up} = recaps(c, {:timed_out, second})
    assert jobs(c, 90_000) == []

    wrote(c, "one", 90_001)
    assert [%{attempts: 1}] = jobs(c, 90_001 + @quiet)
  end

  test "a session that ran out of time rests though it worked again while it was asked", c do
    wrote(c, "one", 10)
    [job] = jobs(c, 10 + @quiet)
    wrote(c, "one", 320)
    at(c, 850)
    assert {:ok, :moved} = recaps(c, {:timed_out, job})
    assert jobs(c, 850 + @rest - 1) == []
    assert [%{attempts: 1}] = jobs(c, 850 + @rest)
  end

  test "the sessions of an agent that is left out stay owed", c do
    wrote(c, "one", 10)
    at(c, 10 + @quiet)
    assert {:ok, []} = recaps(c, {:claim, 5, %{agents: ["codex"], asked: []}})

    assert {:ok, [%{native_id: "one", attempts: 1}]} =
             recaps(c, {:claim, 5, %{agents: ["claude"], asked: []}})
  end

  # The hold is a time of day, and an ask lasts longer than that on a computer
  # that slept meanwhile.
  test "a session still asked is left as it is, however late it is", c do
    wrote(c, "one", 10)
    [job] = jobs(c, 10 + @quiet)
    at(c, 400)
    assert {:ok, :retry} = recaps(c, {:failed, job})
    [second] = jobs(c, 400 + @retry)
    at(c, 50_000)
    left = %{agents: [], asked: [second.task_id]}
    assert {:ok, []} = recaps(c, {:claim, 5, left})
    assert {:ok, :given_up} = recaps(c, {:failed, second})
  end

  test "a turn that ends while its session is asked is asked for too", c do
    wrote(c, "one", 10)
    [job] = jobs(c, 10 + @quiet)
    wrote(c, "one", 320)
    assert {:ok, :told} = recaps(c, {:answered, job, @answer})
    assert %{recap: %{"covers" => covers}, at: at} = List.last(told(c))
    assert covers == @start + 10
    assert at == @start + 320
    assert [%{turn_at: turn}] = jobs(c, 320 + @quiet)
    assert turn == @start + 320
  end

  test "a failure told late takes nothing from the newer turn", c do
    wrote(c, "one", 10)
    [job] = jobs(c, 10 + @quiet)
    wrote(c, "one", 320)
    assert {:ok, :moved} = recaps(c, {:failed, job})
    assert [_] = jobs(c, 320 + @quiet)
  end

  test "a session still at work is asked later without losing a try", c do
    wrote(c, "one", 10)
    [job] = jobs(c, 10 + @quiet)
    at(c, 400)
    assert {:ok, :waiting} = recaps(c, {:later, job})
    assert jobs(c, 400 + @retry - 1) == []
    assert [%{attempts: 1, quiet_s: 690} = job] = jobs(c, 400 + @retry)
    assert {:ok, :retry} = recaps(c, {:failed, job})
  end

  test "sessions last used before their project kept recaps are never asked", c do
    assert {:ok, :kept} = keep(c, [])
    wrote(c, "old", 10)
    at(c, 1_000)
    assert {:ok, :kept} = keep(c, ["orchard-project"])
    # An old session found only now is old all the same.
    wrote(c, "older", 1_010, %{updated_at: @start + 500})
    assert told(c) == []
    assert jobs(c, 90_000) == []

    wrote(c, "old", 90_001)
    assert [%{native_id: "old"}] = jobs(c, 90_001 + @quiet)
  end

  test "nothing is asked in a folder that is not approved, or of a session in no project", c do
    assert {:ok, :kept} = keep(c, ["orchard-project", "cellar-project"])
    cellar = %{cwd: "/work/cellar", root: "/work/cellar"}
    wrote(c, "locked", 10, Map.merge(cellar, Map.delete(folder("cellar"), :cwd)))
    wrote(c, "loose", 11, %{project_id: nil})
    assert told(c) == []
    assert jobs(c, 90_000) == []
  end

  test "a project that stops keeping recaps asks for none and owes none", c do
    wrote(c, "one", 10)
    assert {:ok, :kept} = keep(c, [])
    assert jobs(c, 90_000) == []
    assert {:ok, :kept} = keep(c, ["orchard-project"])
    assert jobs(c, 180_000) == []
  end

  # Its agent no longer holds what the first recaps told of, so its next
  # question brings it, and the home has the lines already.
  test "the next question carries the last recap and what was settled, and only new lines go home",
       c do
    wrote(c, "one", 10)
    [%{last: nil} = job] = jobs(c, 10 + @quiet)
    first = %{@answer | settled: ["The pears weigh 12 kilos.", "Orla buys the scale."]}
    assert {:ok, :told} = recaps(c, {:answered, job, first})
    assert List.last(told(c)).recap["settled"] == first.settled

    wrote(c, "one", 90_001)
    [job] = jobs(c, 90_001 + @quiet)
    assert {:ok, %{text: "The pears are counted.", settled: lines}} = Recap.from_kept(job.last)
    assert Enum.map(lines, & &1.text) == first.settled
    assert Enum.map(lines, & &1.at) == List.duplicate(@start + 10 + @quiet, 2)

    second = %{
      @answer
      | text: "The plums are next.",
        settled: ["orla buys  the scale", "Teo has it."]
    }

    assert {:ok, :told} = recaps(c, {:answered, job, second})
    assert List.last(told(c)).recap["settled"] == ["Teo has it."]

    wrote(c, "one", 180_001)
    [job] = jobs(c, 180_001 + @quiet)
    assert {:ok, :told} = recaps(c, {:answered, job, %{@answer | settled: ["Teo has it."]}})
    # With nothing new it names no line at all.
    refute Map.has_key?(List.last(told(c)).recap, "settled")
  end

  # Off and on again while this computer was away: all it is told is another count.
  test "a project switched on anew starts with nothing of before", c do
    wrote(c, "one", 10)
    [job] = jobs(c, 10 + @quiet)
    assert {:ok, :told} = recaps(c, {:answered, job, %{@answer | settled: ["Teo has it."]}})
    wrote(c, "one", 320)

    assert {:ok, :kept} = keep(c, ["orchard-project"], 3)
    assert jobs(c, 90_000) == []
    wrote(c, "one", 90_001)
    assert List.last(told(c)).recap["drops"] == 3
    assert [%{last: nil}] = jobs(c, 90_001 + @quiet)
  end

  test "an answer for a session forgotten meanwhile goes nowhere", c do
    wrote(c, "one", 10)
    [job] = jobs(c, 10 + @quiet)
    assert {:ok, %{rows: [%{revision: rev}]}} = catalog(c, {:list, c.source, %{limit: 5}})
    assert {:ok, :forgotten} = catalog(c, {:forget, c.source, job.task_id, rev})
    assert {:ok, :gone} = recaps(c, {:answered, job, @answer})
    assert length(told(c)) == 1
    assert jobs(c, 90_000) == []
  end

  test "access taken from a folder takes the recaps of its sessions home", c do
    wrote(c, "one", 10)
    [job] = jobs(c, 10 + @quiet)
    assert {:ok, :told} = recaps(c, {:answered, job, @answer})
    assert {:ok, %{revision: rev}} = catalog(c, {:folder, c.source, "orchard"})
    assert {:ok, {:revoked, ["orchard"]}} = catalog(c, {:ungrant, c.source, "orchard", rev})
    assert %{"title" => "Session one", "project_id" => nil} = List.last(told(c)).recap
  end

  test "marking, asking and telling leave the session's own row as it is", c do
    wrote(c, "one", 10)
    assert {:ok, %{rows: [before], revision: index}} = catalog(c, {:list, c.source, %{limit: 5}})
    [job] = jobs(c, 10 + @quiet)
    assert {:ok, :told} = recaps(c, {:answered, job, @answer})
    assert {:ok, %{rows: [now], revision: ^index}} = catalog(c, {:list, c.source, %{limit: 5}})
    assert Map.take(now, [:revision, :updated_at]) == Map.take(before, [:revision, :updated_at])
  end

  test "the last used are asked first, no more than asked for", c do
    for {id, at} <- [{"one", 10}, {"two", 20}, {"three", 30}], do: wrote(c, id, at)
    at(c, 1_000)
    assert {:ok, [%{native_id: "three"}, %{native_id: "two"}]} = claim(c, 2)
    assert {:ok, [%{native_id: "one"}]} = claim(c, 2)
  end
end
