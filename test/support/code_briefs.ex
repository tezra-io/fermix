defmodule FermixTestSupport.CodeBriefs do
  @moduledoc "Isolated owner, home and CLI inventory with an observable summarizer."
  import ExUnit.Assertions
  import ExUnit.Callbacks
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]
  alias FermixCore.Coding.Index
  alias FermixCore.Coding.Service
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  @spec start!() :: map()
  def start! do
    root = SafeRm.make_tmp_dir!("code-briefs")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    dir = Path.join(root, "Checkout")
    File.mkdir_p!(Path.join(dir, ".git"))
    store = CodingStore.start!()

    repo =
      start_supervised!(
        {Repo,
         name: nil, enabled: true, coding_store: store, database_path: Path.join(root, "home.db")}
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
         scan: fn _, _, _ -> {:ok, %{changed: 0, cursor: nil}} end}
      )

    check = fn vendor, _ -> %{vendor: vendor, account_id: "cli", ready: true, state: :ready} end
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

    assert {:ok, %{folders: [%{folder_id: folder, revision: rev}]}} =
             Service.call(s, request(s, "folders"))

    assert {:ok, _} =
             Service.call(s, request(s, "grant", %{"folder_id" => folder, "expected_rev" => rev}))

    assert {:ok, %{projects: [%{project_id: project}]}} = Service.call(s, request(s, "projects"))
    assert {:ok, all} = MachineStore.operation({:catalog, :sources}, server: store)
    source = Enum.find(all, &(&1.vendor == "codex"))

    %{
      s: s,
      opts: opts,
      project: project,
      dir: dir,
      folder: folder,
      store: store,
      source: source,
      key: key,
      now: now
    }
  end

  @spec observe(map(), integer(), String.t()) :: :ok
  def observe(c, n, title \\ "Delay the rollout.") do
    row = %{
      native_id: "cli-#{n}",
      source: "cli",
      updated_at: c.now + n,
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
    assert {:ok, %{routes: [%{route_id: route}]}} = call(c, "options")

    assert {:ok, %{revision: generation}} =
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
