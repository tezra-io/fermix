defmodule FermixTestSupport.CodeProjects do
  @moduledoc """
  A home of its own with one approved project per name, and sessions of theirs
  whose agents gave recaps without any CLI.
  """
  import ExUnit.Assertions
  import ExUnit.Callbacks
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Home.Status
  alias FermixCore.Coding.Home.Sync
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  # The account the fake CLI is signed in to.
  @account "cli_account_7f3c"

  @doc "One granted repository per name; the first name is the project `c.project` names."
  @spec start!([String.t()]) :: map()
  def start!(names \\ ["Checkout"]) when is_list(names) and names != [] do
    root = SafeRm.make_tmp_dir!("code-projects")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    for name <- names, do: File.mkdir_p!(Path.join([root, name, ".git"]))
    now = 1_800_000_000
    clock = start_supervised!({Agent, fn -> now end}, id: make_ref())
    store = CodingStore.start!(clock: fn -> Agent.get(clock, & &1) end)

    repo =
      start_supervised!(
        {Repo,
         name: nil, enabled: true, coding_store: store, database_path: Path.join(root, "home.db")},
        id: make_ref()
      )

    index =
      start_supervised!(
        {Index,
         name: nil,
         store: store,
         repo: repo,
         enabled?: fn -> true end,
         watch: fn _ -> {:ok, []} end,
         profile_mark: fn _ -> :fixture end,
         scan: fn _, _, _ -> {:ok, %{changed: 0, cursor: nil}} end},
        id: make_ref()
      )

    check = fn vendor, _ ->
      %{vendor: vendor, account_id: @account, ready: true, state: :ready}
    end

    opts = [
      repo: repo,
      index: index,
      check: check,
      profile_mark: fn _ -> :fixture end,
      passive: check,
      computer_name: "VM",
      always_on?: true,
      enabled?: fn -> true end,
      computers: fn -> {:ok, []} end,
      epoch: 1,
      os_home: root,
      home: Path.join(root, "private"),
      protected: [],
      # A busy machine takes longer to say what its sessions do than a page waits.
      status_ms: 10_000,
      clock: fn -> Agent.get(clock, & &1) * 1000 end
    ]

    opts = opts ++ CodingDriver.usage()

    identity = %{
      device: "phone",
      client: :phone,
      role: :primary,
      caller: :independent,
      owner: "main"
    }

    assert {:ok, s, _} = Service.open(identity, opts)
    assert {:ok, _} = Service.call(s, request(s, "continue", %{"expected_rev" => 0}))

    assert {:ok, %{"folders" => folders}} = Service.call(s, request(s, "folders"))
    assert length(folders) == length(names)

    for %{"folder_id" => folder, "revision" => rev} <- folders do
      grant = %{"folder_id" => folder, "expected_rev" => rev}
      assert {:ok, _} = Service.call(s, request(s, "grant", grant))
    end

    assert {:ok, %{"projects" => rows}} = Service.call(s, request(s, "projects"))
    assert {:ok, all} = MachineStore.operation({:catalog, :sources}, server: store)
    source = Enum.find(all, &(&1.vendor == "codex"))

    projects =
      for %{"project_id" => id, "label" => label, "destinations" => [%{"folder_id" => folder}]} <-
            rows,
          do: %{project: id, label: label, folder: folder, dir: Path.join(root, label)}

    main = Enum.find(projects, &(&1.label == hd(names)))

    %{
      s: s,
      opts: opts,
      project: main.project,
      dir: main.dir,
      folder: main.folder,
      projects: projects,
      store: store,
      source: source,
      now: now,
      clock: clock
    }
  end

  @doc "The same fixture, aimed at another of its projects."
  @spec project(map(), String.t()) :: map()
  def project(c, label) do
    p = Enum.find(c.projects, &(&1.label == label))
    %{c | project: p.project, folder: p.folder, dir: p.dir}
  end

  @doc "CLI session `n` saved new activity, at `c.now + n` unless `at` names a later second."
  @spec observe(map(), integer(), String.t(), integer() | nil) :: :ok
  def observe(c, n, title \\ "Delay the rollout.", at \\ nil) do
    assert {:ok, %{cwd: cwd, root: root}} = Folders.folder(c.dir, c.s, c.opts)

    row = %{
      native_id: "cli-#{n}",
      source: "cli",
      updated_at: at || c.now + n,
      title: title,
      cwd: cwd,
      root: root,
      folder_id: c.folder,
      project_id: c.project
    }

    assert {:ok, 1} =
             MachineStore.operation({:catalog, {:delta, c.source, [row]}}, server: c.store)

    :ok
  end

  @doc """
  What `Executor.Recaps` and the home's changes do for CLI session `n`: it
  worked after its project was told to keep recaps, went quiet, its agent
  answered with `text`, and the home has it. Its turn ended `n` seconds in, or
  at `facts[:at]`. Answers the session's task ID.
  """
  @spec recap(map(), integer(), String.t(), keyword()) :: String.t()
  def recap(c, n, text, facts \\ []) do
    assert :ok = Sync.keep(c.s)
    used = Keyword.get(facts, :at, n)
    :ok = observe(c, n, Keyword.get(facts, :title, "Delay the rollout."), c.now + used)
    # Quiet since the turn for longer than a claim waits.
    at(c, used + 301)

    assert {:ok, jobs} = recaps(c, {:claim, 8})
    job = Enum.find(jobs, &(&1.native_id == "cli-#{n}"))
    assert job, "session cli-#{n} is not asked for a recap: #{inspect(jobs)}"

    answer = %{
      text: text,
      next_step: facts[:next_step],
      settled: Keyword.get(facts, :settled, []),
      branch: Keyword.get(facts, :branch, "main"),
      outcome: Keyword.get(facts, :outcome, "completed")
    }

    assert {:ok, :told} = recaps(c, {:answered, job, answer})
    assert {:ok, _} = Sync.flush(c.s, server: c.s.repo)
    job.task_id
  end

  @doc """
  Fermix runs session `task`'s first turn in the project's folder: at work,
  until `{:question, ...}` or a settled turn says otherwise. A turn's times are
  the database's own, so the clock goes back to before all of them.
  """
  @spec turn!(map(), String.t(), String.t()) :: map()
  def turn!(c, task, title) do
    at(c, -c.now)
    assert :ok = Sync.keep(c.s)
    first = %{action: "start", holder: "thread-" <> task, expected_rev: 0, title: title}
    run!(c, Map.put(first, :task_id, task), "native-" <> task)
  end

  @doc "Fermix runs the next turn of the session called `title`, at work as `turn!/3` leaves one."
  @spec continue!(map(), String.t()) :: map()
  def continue!(c, title) do
    assert {:ok, %{rows: rows}} = catalog(c, {:list, c.source, %{limit: 50}})
    assert %{task_id: task} = Enum.find(rows, &(&1.title == title))
    assert {:ok, row} = catalog(c, {:open, c.source, task})
    next = %{action: "continue", holder: row.thread_id, expected_rev: row.revision}
    run!(c, Map.put(next, :task_id, task), row.native_id)
  end

  defp run!(c, turn, native) do
    machine = &MachineStore.operation(&1, server: c.store)
    assert {:ok, %{revision: rev}} = catalog(c, {:folder, c.source, c.folder})
    assert {:ok, %{cwd: cwd, root: root}} = Folders.folder(c.dir, c.s, c.opts)

    claim = %{
      actor: "phone",
      home: c.s.home,
      owner: c.s.owner,
      source: :code,
      request_id: turn.task_id,
      digest: turn.task_id,
      generation: "lease",
      limit: 4,
      roots: [root],
      cwd: cwd,
      folder_id: c.folder,
      folder_revision: rev,
      project_id: c.project,
      profile: c.source.generation,
      agent: c.source.vendor,
      turn_id: "turn-" <> turn.task_id,
      vendor_config: %{},
      fingerprint: Protocol.digest(%{})
    }

    assert {:ok, {:new, r}} = machine.({:turn, {:begin, Map.merge(claim, turn)}})
    assert {:ok, :dispatching} = machine.({:dispatch, r.thread_id, r.generation, "worker", 123})
    bound = {:bound, native, nil, nil, %{}}
    assert {:ok, :running} = machine.({:turn, {:transition, r, bound}})
    r
  end

  defp catalog(c, op), do: MachineStore.operation({:catalog, op}, server: c.store)

  @doc "It is `seconds` after `c.now` for the computer's store and the home."
  @spec at(map(), integer()) :: :ok
  def at(c, seconds), do: Agent.update(c.clock, fn _ -> c.now + seconds end)

  @doc "The project as the home reads it, up to `limit` of its sessions after `from`."
  @spec sessions(map(), [term()] | nil, pos_integer()) :: {:ok, map()} | {:error, term()}
  def sessions(c, from \\ nil, limit \\ 20),
    do: Status.project(Map.take(c.s, [:home, :owner]), c.project, from, limit, c.opts)

  @spec recaps(map(), tuple()) :: {:ok, term()} | {:error, term()}
  def recaps(c, op), do: MachineStore.operation({:recaps, op}, server: c.store)

  @spec call(map(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def call(c, type, data \\ %{}) do
    data = Map.put(data, "project_id", c.project)
    Service.call(c.s, request(c.s, "project_" <> type, data))
  end
end
