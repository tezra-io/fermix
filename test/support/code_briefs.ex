defmodule FermixTestSupport.CodeBriefs do
  @moduledoc "Isolated owner, home and CLI inventory with an observable summarizer."
  import ExUnit.Assertions
  import ExUnit.Callbacks
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  # The account the fake CLI is signed in to, which no brief may name.
  @account "cli_account_7f3c"

  @doc "One granted repository per name; the first name is the project `c.project` names."
  @spec start!([String.t()]) :: map()
  def start!(names \\ ["Checkout"]) when is_list(names) and names != [] do
    root = SafeRm.make_tmp_dir!("code-briefs")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    for name <- names, do: File.mkdir_p!(Path.join([root, name, ".git"]))
    store = CodingStore.start!()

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

    test = self()

    key = %{
      provider: :openai,
      model: "fixture",
      auth_mode: :api_key,
      base_url: "https://test.invalid"
    }

    now = 1_800_000_000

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
      brief_enabled?: fn -> true end,
      brief_now: fn -> now end,
      brief_routes: fn -> {:ok, [{key, [recipient: test]}]} end,
      brief_adapter: __MODULE__
    ]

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
      account: @account,
      key: key,
      now: now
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
    row = %{
      native_id: "cli-#{n}",
      source: "cli",
      updated_at: at || c.now + n,
      title: title,
      cwd: c.dir,
      root: c.dir,
      folder_id: c.folder,
      project_id: c.project
    }

    assert {:ok, 1} =
             MachineStore.operation({:catalog, {:delta, c.source, [row]}}, server: c.store)

    :ok
  end

  @spec call(map(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def call(c, type, data \\ %{}) do
    Service.call(c.s, request(c.s, "brief_" <> type, Map.put(data, "project_id", c.project)))
  end

  @spec select(map(), non_neg_integer()) :: map()
  def select(c, rev \\ 0) do
    assert {:ok, %{"routes" => [%{"route_id" => route}]}} = call(c, "options")

    assert {:ok, %{"revision" => generation}} =
             call(c, "select", %{"route_id" => route, "expected_rev" => rev})

    Map.put(c, :gen, generation)
  end

  @spec at(map(), integer()) :: keyword()
  def at(c, seconds), do: Keyword.put(c.opts, :brief_now, fn -> c.now + seconds end)

  @spec chat(list(), list(), keyword()) :: {:ok, map()}
  def chat([%{role: "system"}, %{role: "user", content: body}] = messages, [], opts) do
    send(Keyword.fetch!(opts, :recipient), {:brief_call, messages, opts})
    %{"sources" => sources} = Jason.decode!(body)
    selection = Enum.map(Enum.take(sources, -2), & &1["id"])

    {:ok,
     %{
       content: Jason.encode!(%{sources: selection}),
       usage: %{input_tokens: 40, output_tokens: 12}
     }}
  end
end
