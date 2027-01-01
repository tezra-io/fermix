defmodule FermixCore.Coding.ServiceTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixCore.Coding.Executor
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.UsageCheck
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Home.Requests
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol
  alias FermixCore.Computers.Outcome
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.CodeNotices
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm

  setup do
    root = SafeRm.make_tmp_dir!("code-service")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    project = Path.join(root, "source")
    File.mkdir_p!(Path.join(project, ".git"))
    machine = CodingStore.start!()

    info = fn
      "codex", _ -> %{vendor: "codex", ready: true, state: :ready, account_id: "account"}
      "claude", _ -> %{vendor: "claude", ready: false, state: :missing}
    end

    {repo, index} = home(root, machine, info)

    active = :"code_service_active_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :unique, name: active})

    opts = [
      active: active,
      repo: repo,
      index: index,
      enabled?: fn -> true end,
      harnesses: [Harness.Codex, Harness.Claude],
      check: info,
      profile_mark: fn _ -> :fixture end,
      passive: fn vendor, _ -> %{vendor: vendor, state: :unverified, ready: false} end,
      os_home: root,
      home: Path.join(root, "private"),
      protected: [],
      always_on?: true,
      computer_name: "Garden VM",
      epoch: 1
    ]

    opts = opts ++ CodingDriver.usage()

    identity = %{
      device: "phone",
      client: :phone,
      caller: :independent,
      role: :primary,
      owner: "main"
    }

    %{opts: opts, identity: identity, store: machine, project: project}
  end

  defp home(root, machine, check) do
    path = Path.join(root, "memory.db")
    repo = {Repo, name: nil, enabled: true, coding_store: machine, database_path: path}
    repo = start_supervised!(repo)
    test = self()

    scan = fn s, _, _ ->
      send(test, {:discovery, s})
      {:ok, %{changed: 0, cursor: nil}}
    end

    index =
      {Index,
       name: nil,
       store: machine,
       profile_mark: fn _ -> :fixture end,
       scan: scan,
       check: check,
       enabled?: fn -> true end,
       watch: fn _ -> {:ok, []} end}

    {repo, start_supervised!(index)}
  end

  # The engine started anew on the files the last one left.
  defp restarted(ctx) do
    for child <- [Index, Repo], do: :ok = stop_supervised(child)
    machine = CodingStore.restart!(ctx.store)
    {repo, index} = home(ctx.opts[:os_home], machine, ctx.opts[:check])
    %{ctx | store: machine, opts: Keyword.merge(ctx.opts, repo: repo, index: index)}
  end

  test "discovery distinguishes a missing committed ledger from an unavailable machine", ctx do
    opts = Keyword.put(ctx.opts, :computers, fn -> {:ok, []} end)
    assert {:ok, _, %{targets: [_]}} = Service.open(ctx.identity, opts)
    %{path: path} = :sys.get_state(ctx.store)
    {:ok, conn} = Exqlite.Sqlite3.open(path, mode: :readwrite)

    try do
      assert :ok = Exqlite.Sqlite3.execute(conn, "DELETE FROM coding_ledger_imports")
    after
      assert :ok = Exqlite.Sqlite3.close(conn)
    end

    assert {:ok, _, hello} = Service.open(ctx.identity, opts)
    assert hello.targets == []
    assert hello.unavailable == [%{name: "Garden VM", reason: :missing_committed_ledger}]
  end

  defp open(ctx, identity) do
    assert {:ok, scope, hello} = Service.open(identity, ctx.opts)
    assert hello.always_on_executor_id == scope.executor_id
    {scope, hello}
  end

  defp request(scope, type, extra \\ %{}) do
    Map.merge(
      %{
        "type" => type,
        "coding_v" => 2,
        "executor_id" => scope.executor_id,
        "binding_revision" => 1,
        "request_id" => "r_" <> type
      },
      extra
    )
  end

  defp first(scope, hello) do
    op =
      request(scope, "coding_continue", %{
        "action_window" => hello.action_window,
        "expected_rev" => 0
      })

    assert {:ok, %{"continued" => true}} = Service.call(scope, op)
  end

  # What each agent's check does in a refresh: an answer, or a function run in
  # the check's own process.
  defp refreshed(ctx, checks, opts \\ []) do
    {scope, hello} = open(ctx, ctx.identity)
    first(scope, hello)
    assert_receive {:discovery, %{vendor: "codex"}}

    check = fn vendor, _ ->
      case Map.fetch!(checks, vendor) do
        found when is_map(found) -> Map.put(found, :vendor, vendor)
        run when is_function(run, 0) -> run.()
      end
    end

    scope = %{scope | opts: Keyword.merge(scope.opts, [check: check] ++ opts)}
    Task.async(fn -> Service.call(scope, request(scope, "coding_refresh")) end)
  end

  @ready %{ready: true, state: :ready, account_id: "account"}

  test "a refresh asks both agents at once, and what one answers waits for no other", ctx do
    test = self()

    waits = fn vendor ->
      fn ->
        send(test, {:asked, vendor, self()})
        receive do: (:answer -> Map.put(@ready, :vendor, vendor))
      end
    end

    refresh = refreshed(ctx, Map.new(~w(codex claude), &{&1, waits.(&1)}))
    assert_receive {:asked, "codex", codex}
    assert_receive {:asked, "claude", claude}
    # Claude Code's sessions are read while Codex has yet to answer.
    send(claude, :answer)
    assert_receive {:discovery, %{vendor: "claude"}}
    assert Process.alive?(refresh.pid)
    send(codex, :answer)
    assert {:ok, %{"agents" => agents}} = Task.await(refresh, 10_000)

    assert for(a <- agents, do: {a["vendor"], a["state"], a["ready"]}) ==
             [{"claude", "ready", true}, {"codex", "ready", true}]
  end

  @tag :capture_log
  test "an agent whose check fails is unread, and the other's answer stands", ctx do
    checks = %{"codex" => fn -> exit(:lost) end, "claude" => @ready}
    refresh = refreshed(ctx, checks)
    assert {:ok, %{"agents" => [claude, codex]}} = Task.await(refresh, 10_000)
    assert_receive {:discovery, %{vendor: "claude"}}
    assert %{"vendor" => "claude", "ready" => true, "state" => "ready"} = claude
    refute Map.has_key?(claude, "account_id")
    assert codex == unread("codex")
    # An unfinished check proves nothing: Codex's sessions stay watched.
    assert %{status: _} = Index.status(ctx.opts[:index])[{home(ctx), "main", "codex"}]
  end

  # Each of the three asks the CLI again, so none repeats what an older check was told.
  test "what a CLI said as it refused to run is in the answer to that check alone", ctx do
    {scope, hello} = open(ctx, ctx.identity)
    first(scope, hello)
    quiet = %{state: :unverified, ready: false, recovery: nil}
    refused = {Map.put(quiet, :vendor_message, "Update it."), %{"vendor_message" => "Update it."}}

    asks = [
      {"coding_continue", %{"action_window" => hello.action_window, "expected_rev" => 0}},
      {"coding_refresh", %{}},
      {"coding_check", %{"agent" => "codex"}}
    ]

    for {found, words} <- [refused, {@ready, %{}}, refused, {quiet, %{}}], {type, more} <- asks do
      check = fn vendor, _ -> Map.put(found, :vendor, vendor) end
      s = %{scope | opts: Keyword.put(scope.opts, :check, check)}
      assert {:ok, answer} = Service.call(s, request(s, type, more))

      for agent <- answer["agents"] || [answer],
          do: assert({type, Map.take(agent, ["vendor_message"])} == {type, words})
    end
  end

  @planned Map.put(@ready, :billing, :subscription)
  @week %{minutes: 10_080, model: nil, used: 41, opens_at: 1_900_300_000, mark: :ok}
  @told %{
    "state" => "read",
    "read_at" => 1_900_000_000,
    "limits" => [
      %{"length" => "Week", "used" => 41, "opens_at" => 1_900_300_000, "mark" => "ok"},
      %{
        "length" => "5 hours",
        "model" => "Meadow",
        "used" => 100,
        "opens_at" => 1_900_300_000,
        "mark" => "used_up"
      }
    ]
  }

  # The scope of an app that draws what is left of a plan, whose harnesses answer, of theirs,
  # what `answers` has for each.
  defp planned(scope, answers) do
    test = self()
    usage = start_supervised!({UsageCheck, name: nil, now: fn -> 1_900_000_000 end})

    ask = fn vendor, _opts ->
      send(test, {:usage_asked, vendor})
      Map.fetch!(answers, vendor)
    end

    more = [draws_usage: true, usage_check: usage, ask_usage: ask]
    %{scope | opts: Keyword.merge(scope.opts, more)}
  end

  test "a harness's entry says what is left of its plan, in each answer that has it", ctx do
    {scope, hello} = open(ctx, ctx.identity)
    first(scope, hello)
    meadow = %{@week | minutes: 300, model: %{label: "Meadow", names: ["m"]}, used: 100}
    limits = {:ok, [@week, %{meadow | mark: :used_up}]}
    s = planned(scope, %{"codex" => limits, "claude" => limits})
    check = fn vendor, _ -> Map.put(@planned, :vendor, vendor) end
    s = %{s | opts: Keyword.put(s.opts, :check, check)}
    consent = %{"action_window" => hello.action_window, "expected_rev" => 0}

    for {type, more} <- [
          {"coding_continue", consent},
          {"coding_refresh", %{}},
          {"coding_check", %{"agent" => "codex"}}
        ] do
      assert {:ok, answer} = Service.call(s, request(s, type, more))
      for agent <- answer["agents"] || [answer], do: assert(agent["usage"] == @told, type)
    end

    # The first asked each once, the second found both read, and the third always asks.
    for vendor <- ~w(claude codex codex), do: assert_received({:usage_asked, ^vendor})
    refute_received {:usage_asked, _}
  end

  @tag :capture_log
  test "a harness with no answer of its plan has its entry all the same", ctx do
    {scope, hello} = open(ctx, ctx.identity)
    first(scope, hello)
    failed = {:error, {"usage", :unreadable_answer}}
    s = planned(scope, %{"codex" => failed, "claude" => {:ok, [@week]}})
    unpaid = %{ready: false, state: :signed_out, recovery: :host}

    check = fn
      "codex", _ -> Map.put(@planned, :vendor, "codex")
      "claude", _ -> Map.put(unpaid, :vendor, "claude")
    end

    s = %{s | opts: Keyword.put(s.opts, :check, check)}
    assert {:ok, %{"agents" => agents}} = Service.call(s, request(s, "coding_refresh"))
    assert [%{"state" => "signed_out"} = claude, %{"ready" => true} = codex] = agents
    refute Map.has_key?(claude, "usage")
    assert codex["usage"] == %{"state" => "unreadable", "read_at" => 1_900_000_000}
    # Nobody is signed in to the other, so it was not asked.
    assert_received {:usage_asked, "codex"}
    refute_received {:usage_asked, _}
  end

  # Such a check says nothing of the account, so the numbers an app draws stand.
  test "a check that could not finish has no plan in its answer, and takes none away", ctx do
    {scope, hello} = open(ctx, ctx.identity)
    first(scope, hello)
    registry = :"code_service_told_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    {:ok, _} = Registry.register(registry, {:index, scope.home, scope.owner}, :desktop)
    s = planned(scope, Map.new(~w(claude codex), &{&1, {:ok, [@week]}}))
    checked = &%{s | opts: Keyword.merge(s.opts, registry: registry, check: &1)}
    signed_in = checked.(fn vendor, _ -> Map.put(@planned, :vendor, vendor) end)
    assert {:ok, %{"agents" => agents}} = Service.call(signed_in, request(s, "coding_refresh"))
    for agent <- agents, do: assert(is_map_key(agent, "usage"))
    for vendor <- ~w(claude codex), do: assert_received({:coding_usage, _, ^vendor, %{}})
    for vendor <- ~w(claude codex), do: assert_received({:usage_asked, ^vendor})
    held = :sys.get_state(s.opts[:usage_check])
    consent = %{"action_window" => hello.action_window, "expected_rev" => 0}

    asks = [
      {"coding_check", %{"agent" => "codex"}},
      {"coding_refresh", %{}},
      {"coding_continue", consent}
    ]

    for state <- [:unverified, :worker_unavailable], {type, more} <- asks do
      found = %{state: state, ready: false, recovery: nil}
      unfinished = checked.(fn vendor, _ -> Map.put(found, :vendor, vendor) end)
      assert {:ok, answer} = Service.call(unfinished, request(s, type, more))

      for agent <- answer["agents"] || [answer] do
        assert agent["state"] == Atom.to_string(state)
        refute Map.has_key?(agent, "usage"), type
      end
    end

    refute_received {:coding_usage, _, _, _}
    refute_received {:usage_asked, _}
    assert :sys.get_state(s.opts[:usage_check]) == held
  end

  # The question of its plan never ends, so an answer that waited for it would not come: what
  # was held before is a minute old and older, and the owner's own check asks whatever is held.
  test "an app that draws no plan asks no harness of one, waits for none and is told none",
       ctx do
    {scope, hello} = open(ctx, ctx.identity)
    first(scope, hello)
    test = self()
    registry = :"code_service_told_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    {:ok, _} = Registry.register(registry, {:index, scope.home, scope.owner}, :phone)
    clock = start_supervised!({Agent, fn -> 1_900_000_000 end})
    usage = start_supervised!({UsageCheck, name: nil, now: fn -> Agent.get(clock, & &1) end})
    check = fn vendor, _ -> Map.put(@planned, :vendor, vendor) end
    more = [registry: registry, usage_check: usage, check: check]
    s = %{scope | opts: Keyword.merge(scope.opts, more)}
    drawing = [draws_usage: true, ask_usage: fn _vendor, _opts -> {:ok, [@week]} end]
    drawing = %{s | opts: Keyword.merge(s.opts, drawing)}
    assert {:ok, %{"agents" => agents}} = Service.call(drawing, request(s, "coding_refresh"))
    for agent <- agents, do: assert(is_map_key(agent, "usage"))
    held = :sys.get_state(usage)
    for vendor <- ~w(claude codex), do: assert_received({:coding_usage, _, ^vendor, %{}})
    Agent.update(clock, &(&1 + 3_600))

    never = fn vendor, _opts ->
      send(test, {:usage_asked, vendor})
      receive do: (:never -> :ok)
    end

    s = %{s | opts: Keyword.put(s.opts, :ask_usage, never)}
    consent = %{"action_window" => hello.action_window, "expected_rev" => 0}

    for {type, more} <- [
          {"coding_continue", consent},
          {"coding_refresh", %{}},
          {"coding_check", %{"agent" => "codex"}}
        ] do
      assert {:ok, answer} = Service.call(s, request(s, type, more))

      for agent <- answer["agents"] || [answer] do
        assert %{"ready" => true, "billing" => "subscription"} = agent
        refute Map.has_key?(agent, "usage"), type
      end
    end

    assert :sys.get_state(usage) == held
    refute_received {:usage_asked, _}
    refute_received {:coding_usage, _, _, _}
  end

  # Neither check ever answers, so only the bound can end them, however slow the
  # computer: an agent that did answer would race it.
  @tag :capture_log
  test "a check that passes its bound leaves its agent unread, and the refresh answers", ctx do
    never = fn -> receive do: (:never -> :ok) end
    checks = %{"codex" => never, "claude" => never}
    refresh = refreshed(ctx, checks, agent_check_ms: 50)
    assert {:ok, %{"agents" => agents}} = Task.await(refresh, 10_000)
    assert agents == [unread("claude"), unread("codex")]
    assert %{status: _} = Index.status(ctx.opts[:index])[{home(ctx), "main", "codex"}]
  end

  defp unread(vendor) do
    %{
      "vendor" => vendor,
      "ready" => false,
      "state" => "worker_unavailable",
      "recovery" => nil
    }
  end

  defp home(ctx) do
    assert {:ok, home} = Repo.coding(:home_id, server: ctx.opts[:repo])
    home
  end

  defmodule RefusingIndex do
    # An index whose store takes in the agents `refused` does not name.
    use GenServer
    def start_link(refused), do: GenServer.start_link(__MODULE__, refused)
    def init(refused), do: {:ok, refused}

    def handle_call({:activate, %{vendor: vendor}}, _from, refused) do
      answer = if vendor in refused, do: {:error, {:store_unavailable, :full}}, else: :ok
      {:reply, answer, refused}
    end
  end

  @tag :capture_log
  test "an agent Code cannot take in is unread, and only a refresh none came of is an error",
       ctx do
    both = %{"codex" => @ready, "claude" => @ready}
    index = start_supervised!({RefusingIndex, ["codex"]}, id: :one)
    assert {:ok, %{"agents" => agents}} = Task.await(refreshed(ctx, both, index: index), 10_000)

    assert for(a <- agents, do: {a["vendor"], a["state"]}) ==
             [{"claude", "ready"}, {"codex", "worker_unavailable"}]

    index = start_supervised!({RefusingIndex, ["codex", "claude"]}, id: :both)

    assert {:error, {:store_unavailable, :full}} =
             Task.await(refreshed(ctx, both, index: index), 10_000)
  end

  test "status cannot manufacture a receipt for a missing or rejected route", ctx do
    {scope, hello} = open(ctx, ctx.identity)
    first(scope, hello)
    linked = Map.put(scope, :peer, %{connected: true})

    send_op =
      request(scope, "coding_turn", %{"expected_rev" => 0, "action_window" => scope.window})

    status = request(scope, "coding_status", %{"original_request_id" => send_op["request_id"]})
    receipt = %{"executor_id" => scope.executor_id, "task_id" => "task", "turn_id" => "turn"}
    lookup = fn _ -> {:ok, receipt} end

    assert {:error, :invalid_receipt} = Requests.once(linked, status, lookup)
    assert {:error, :forbidden} = Requests.once(linked, send_op, fn _ -> {:error, :forbidden} end)
    assert {:error, :invalid_receipt} = Requests.once(linked, status, lookup)
  end

  test "a local request left claimed is settled by a status check on its id", ctx do
    {scope, hello} = open(ctx, ctx.identity)
    first(scope, hello)

    send_op =
      request(scope, "coding_turn", %{"expected_rev" => 0, "action_window" => scope.window})

    # The engine stopped between the home's claim and its record of the reply.
    assert :engine_stopped = catch_throw(Requests.once(scope, send_op, &throw_stopped/1))
    twice = fn _ -> flunk("dispatched twice") end
    assert {:error, :outcome_unknown} = Requests.once(scope, send_op, twice)

    # This computer's own status view, as `Route.call/2` brings back what
    # `Execution.status/2` answers.
    view = %{
      "executor_id" => scope.executor_id,
      "task_id" => "task",
      "thread_id" => "thread",
      "turn_id" => "turn",
      "revision" => 1,
      "status" => "running"
    }

    status = request(scope, "coding_status", %{"original_request_id" => send_op["request_id"]})
    assert {:ok, ^view} = Requests.once(scope, status, fn _ -> {:ok, view} end)

    assert {:ok, %{"task_id" => "task", "turn_id" => "turn"}} =
             Requests.once(scope, send_op, twice)
  end

  defp throw_stopped(_scope), do: throw(:engine_stopped)

  test "a repeated request answers with the first answer's receipt, in the same shape", ctx do
    {scope, hello} = open(ctx, ctx.identity)
    first(scope, hello)
    linked = Map.put(scope, :peer, %{connected: true})

    send_op =
      request(scope, "coding_turn", %{"expected_rev" => 0, "action_window" => scope.window})

    receipt = %{
      "executor_id" => scope.executor_id,
      "task_id" => "task",
      "turn_id" => "turn",
      "status" => "running"
    }

    answer = Map.put(receipt, "title", "Fix the sign-in page")
    assert {:ok, ^answer} = Requests.once(linked, send_op, fn _ -> {:ok, answer} end)
    twice = fn _ -> flunk("dispatched twice") end
    assert {:ok, ^receipt} = Requests.once(linked, send_op, twice)
  end

  test "a Stop queued for an offline computer answers in one shape however it is asked", ctx do
    {scope, hello} = open(ctx, ctx.identity)
    first(scope, hello)
    offline = Map.put(scope, :peer, %{connected: false})
    fields = %{"task_id" => "task", "turn_id" => "turn", "expected_rev" => 1}
    stop = request(scope, "coding_cancel", Map.put(fields, "action_window", scope.window))
    never = fn _ -> flunk("a Stop for an offline computer was sent") end

    pending = %{
      "status" => "stop_pending",
      "task_id" => "task",
      "turn_id" => "turn",
      "executor_id" => scope.executor_id
    }

    assert {:ok, ^pending} = Requests.once(offline, stop, never)
    assert {:ok, ^pending} = Requests.once(offline, stop, never)
    lookup = request(scope, "coding_status", %{"original_request_id" => stop["request_id"]})
    assert {:ok, ^pending} = Requests.once(offline, lookup, never)
  end

  # A Stop queued for an offline computer, its delivery failed once and
  # marked so, as `Home.Stops` marks it.
  defp undelivered_stop(ctx) do
    {scope, hello} = open(ctx, ctx.identity)
    first(scope, hello)
    offline = Map.put(scope, :peer, %{connected: false})
    fields = %{"task_id" => "task", "turn_id" => "turn", "expected_rev" => 1}
    stop = request(scope, "coding_cancel", Map.put(fields, "action_window", scope.window))
    never = fn _ -> flunk("a Stop for an offline computer was sent") end
    assert {:ok, %{"status" => "stop_pending"}} = Requests.once(offline, stop, never)
    stops = &Repo.coding({:route, {:stop, &1}}, server: scope.repo)
    assert {:ok, [[actor, id, digest | _]]} = stops.({:pending, scope})
    assert {:ok, true} = stops.({:undelivered, scope, %{actor: actor, id: id, digest: digest}})
    scope
  end

  # The warning a Stop not delivered starts closes when an answer ends it,
  # and also when unpairing or pairing its device again withdraws it.
  test "a Stop not delivered that unpairing its device withdraws closes its warning", ctx do
    scope = undelivered_stop(ctx)

    log =
      capture_log(fn ->
        assert {:ok, :revoked} = Repo.coding({:revoke_all, scope.device}, server: scope.repo)
      end)

    assert log =~ "the queued Stop for #{scope.executor_id} that was not delivered is withdrawn"
  end

  test "a Stop not delivered that pairing its device again withdraws closes its warning", ctx do
    scope = undelivered_stop(ctx)
    assert {:ok, :pending} = Repo.coding({:begin_continue, scope, "again"}, server: scope.repo)
    renewed = %{scope | generation: scope.generation <> "-renewed"}

    log =
      capture_log(fn ->
        assert {:ok, :granted} =
                 Repo.coding({:grant_device, renewed, "again"}, server: scope.repo)
      end)

    assert log =~ "the queued Stop for #{scope.executor_id} that was not delivered is withdrawn"
    assert {:ok, []} = Repo.coding({:route, {:stop, {:pending, renewed}}}, server: scope.repo)
  end

  @linked "ex_" <> String.duplicate("a1", 16)

  # A computer linked to this home. It answers as this computer's own
  # executor does, and its answer crosses the link as JSON, the way
  # `Computers.call/6` brings one back.
  defp studio do
    offer = %{id: "coding", state: :on, detail: "2.#{@linked}.1.11"}
    %{device_id: "studio", name: "Studio", connected: true, offers: [offer]}
  end

  defp over_link(scope) do
    answering = Map.put(scope, :authorized?, fn -> true end)

    invoke = fn %{device_id: device}, _capability, _op, %{"request" => req}, _actor, _opts ->
      {:ok, view} = Executor.call(answering, req)
      sent = %Outcome{invocation: "link", status: :ok, result: %{"result" => view}}
      {header, payload} = Outcome.to_wire(sent)
      {:ok, received} = Outcome.from_wire(header, payload)
      {:ok, %{received | computer: device}}
    end

    %{scope | opts: Keyword.put(scope.opts, :invoke, invoke)}
  end

  test "one reader reads a session list alike from this computer and from a linked one", ctx do
    ctx = %{ctx | opts: Keyword.put(ctx.opts, :computers, fn -> {:ok, [studio()]} end)}
    {scope, _, _} = session(ctx, "Feature")
    scope = over_link(scope)
    linked = %{"executor_id" => @linked, "binding_revision" => 1}
    consent = %{"action_window" => scope.window, "expected_rev" => 0}
    continue = request(scope, "coding_continue", Map.merge(linked, consent))
    assert {:ok, %{"continued" => true}} = Service.call(scope, continue)

    read = fn list ->
      assert {:ok, %{"rows" => [%{"title" => title, "unread_count" => 0}]}} =
               Service.call(scope, list)

      title
    end

    list = request(scope, "coding_list")
    assert read.(Map.merge(list, linked)) == "Feature"
    assert read.(list) == "Feature"
  end

  # The linked computer does not know this home's phones, so the home takes
  # back a code it asked for on one's behalf.
  test "a revoked phone's waiting sign-in on a linked computer is cancelled there", ctx do
    ctx = signing_in_there(ctx)
    registry = ctx.opts[:registry]
    {scope, consent} = continued_there(ctx, ctx.identity)
    begin = Map.put(consent, "agent", "codex")

    assert {:ok, %{"login_id" => "attempt1"}} =
             Service.call(scope, request(scope, "coding_login_begin", begin))

    assert_receive {:asked, %{"type" => "coding_login_begin"}}
    [{first, _}] = Registry.lookup(registry, {:linked_login, "attempt1"})
    ended = Process.monitor(first)

    # The phone comes back in another window, which alone can cancel it now.
    {scope, _} = open(%{ctx | opts: scope.opts}, ctx.identity)
    again = Map.merge(begin, %{"action_window" => scope.window, "request_id" => "again"})
    assert {:ok, _} = Service.call(scope, request(scope, "coding_login_begin", again))
    assert_receive {:DOWN, ^ended, :process, ^first, :normal}, 10_000
    window = scope.window
    assert :ok = Service.revoke("another phone", scope.opts)
    assert :ok = Service.revoke(scope.device, scope.opts)

    assert_receive {:asked, %{"type" => "coding_login_cancel"} = cancel}, 10_000
    assert %{"login_id" => "attempt1", "action_window" => ^window, "expected_rev" => 1} = cancel
    assert :ok = Protocol.validate(cancel)
    refute_received {:asked, %{"type" => "coding_login_cancel"}}
  end

  # A linked computer that signs its Codex in, and tells the test what it is asked.
  defp signing_in_there(ctx) do
    registry = :"code_service_clients_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    sessions = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    test = self()

    invoke = fn %{device_id: device}, _capability, _op, %{"request" => req}, _actor, _opts ->
      send(test, {:asked, req})
      view = %{"continued" => true, "login_id" => "attempt1", "revision" => 1}
      {:ok, %Outcome{status: :ok, computer: device, result: %{"result" => view}}}
    end

    more = [
      computers: fn -> {:ok, [studio()]} end,
      invoke: invoke,
      registry: registry,
      sessions: sessions
    ]

    %{ctx | opts: Keyword.merge(ctx.opts, more)}
  end

  defp continued_there(ctx, identity) do
    {scope, _} = open(ctx, identity)

    consent = %{
      "executor_id" => @linked,
      "binding_revision" => 1,
      "action_window" => scope.window,
      "expected_rev" => 0
    }

    assert {:ok, _} = Service.call(scope, request(scope, "coding_continue", consent))
    {scope, consent}
  end

  defp desktop(ctx, device), do: %{ctx.identity | client: :desktop, device: device}

  test "a desktop app is told which computer it runs on, and a phone of none", ctx do
    ctx = %{ctx | opts: Keyword.put(ctx.opts, :computers, fn -> {:ok, [studio()]} end)}

    marked = fn identity ->
      {scope, hello} = open(ctx, identity)
      assert {:ok, _, %{targets: targets}} = Service.targets(scope)
      assert targets == hello.targets
      assert [_, _] = targets
      for %{this_computer: true} = target <- targets, do: target.name
    end

    assert marked.(desktop(ctx, Service.local_desktop())) == ["Garden VM"]
    assert marked.(desktop(ctx, "studio")) == ["Studio"]
    assert marked.(desktop(ctx, "another")) == []
    assert marked.(ctx.identity) == []
    assert marked.(%{ctx.identity | device: "studio"}) == []
  end

  # The browser is sent back to its own computer, where Codex waits only when
  # it runs there too.
  test "the app catches the browser's answer for a Codex on another computer", ctx do
    ctx = signing_in_there(ctx)

    for {device, catches} <- [{Service.local_desktop(), "app"}, {"studio", "cli"}] do
      {scope, consent} = continued_there(ctx, desktop(ctx, device))
      begin = Map.merge(consent, %{"agent" => "codex", "method" => "browser"})
      sent = request(scope, "coding_login_begin", begin)

      assert {:ok, %{"login_id" => "attempt1", "callback" => ^catches}} =
               Service.call(scope, sent)

      # A repeat of the same request is answered from its receipt.
      assert {:ok, %{"callback" => ^catches}} = Service.call(scope, sent)
      assert_receive {:asked, %{"type" => "coding_login_begin", "method" => "browser"}}
      refute_received {:asked, %{"type" => "coding_login_begin"}}

      assert :ok = Service.revoke(device, scope.opts)
      assert_receive {:asked, %{"type" => "coding_login_cancel"} = cancel}, 10_000
      assert :ok = Protocol.validate(cancel)
    end
  end

  test "a phone is offered no sign-in in the browser, which it could not finish", ctx do
    ctx = signing_in_there(ctx)
    {scope, consent} = continued_there(ctx, ctx.identity)
    begin = Map.merge(consent, %{"agent" => "codex", "method" => "browser"})
    sent = request(scope, "coding_login_begin", begin)
    assert {:error, :login_unavailable} = Service.call(scope, sent)
    refute_received {:asked, %{"type" => "coding_login_begin"}}
  end

  test "a suggested Always On VM is distinct from an explicitly saved destination", ctx do
    {scope, hello} = open(ctx, ctx.identity)
    assert hello.preference == %{executor_id: nil, revision: 0}
    first(scope, hello)

    pick =
      request(scope, "coding_default", %{
        "expected_rev" => 0,
        "action_window" => hello.action_window,
        "clear" => false
      })

    assert {:ok, %{"revision" => 1, "executor_id" => id}} = Service.call(scope, pick)
    assert id == scope.local_id
    {other, reopened} = open(ctx, %{ctx.identity | device: "tablet"})
    assert reopened.preference == %{executor_id: id, revision: 1}
    assert {:error, :continue_required} = Service.call(other, request(other, "coding_list"))
    changed = Map.merge(pick, %{"request_id" => "clear", "clear" => true})
    assert {:error, {:stale_revision, 1}} = Service.call(scope, changed)

    assert {:ok, %{"executor_id" => nil, "revision" => 2}} =
             Service.call(scope, %{changed | "expected_rev" => 1, "request_id" => "clear2"})
  end

  test "pair identity is mandatory and never accepted from payload", ctx do
    for changes <- [
          %{role: :device},
          %{role: :candidate},
          %{caller: :daemon_descendant},
          %{client: :telegram},
          %{client: :job},
          %{owner: "guest"},
          %{device: nil}
        ] do
      assert {:error, :not_authorized} = Service.open(Map.merge(ctx.identity, changes), ctx.opts)
    end

    assert {:error, :disabled} =
             Service.open(ctx.identity, [enabled?: fn -> false end] ++ ctx.opts)

    {scope, _} = open(ctx, ctx.identity)

    assert {:error, :unknown_field} =
             Service.call(scope, request(scope, "coding_list", %{"actor" => "owner"}))

    different = request(scope, "coding_list", %{"executor_id" => "different"})
    computers = &%{scope | opts: Keyword.put(scope.opts, :computers, fn -> &1 end)}
    # With no list of computers to read, nothing says whose it is.
    unread = computers.({:error, :not_started})
    assert {:error, :executor_unavailable} = Service.call(unread, different)
    assert {:error, :wrong_executor} = Service.call(computers.({:ok, []}), different)

    assert {:error, :continue_required} = Service.call(scope, request(scope, "coding_list"))
    refute_received {:discovery, _}
  end

  test "a computer its owner runs offers the Codex device sign-in; a managed service points at the host",
       ctx do
    passive = fn vendor, _ ->
      recovery = if vendor == "codex", do: :device_code, else: :host
      %{vendor: vendor, state: :signed_out, ready: false, recovery: recovery}
    end

    offered = fn more ->
      opts = Keyword.merge(ctx.opts, [passive: passive, check: passive] ++ more)
      assert {:ok, s, %{targets: [target]} = hello} = Service.open(ctx.identity, opts)
      first(s, hello)
      check = request(s, "coding_check", %{"agent" => "codex"})
      assert {:ok, %{"recovery" => checked}} = Service.call(s, check)
      {Map.new(target.agents, &{&1.vendor, &1.recovery}), checked}
    end

    assert {%{"codex" => :device_code, "claude" => :host}, "device_code"} = offered.([])

    assert {%{"codex" => :host, "claude" => :host}, "host"} =
             offered.(vendor_opts: [deployment: :managed])
  end

  test "Code follows another CLI login without asking, and the sign-in alert follows it too",
       ctx do
    {scope, hello} = open(ctx, ctx.identity)
    first(scope, hello)
    assert_receive {:discovery, source}
    check = request(scope, "coding_check", %{"agent" => "codex"})
    inbox = request(scope, "coding_inbox")
    now = 1_900_000_000

    login = fn account, at ->
      probe = fn v, _ ->
        %{vendor: v, ready: true, state: :ready, account_id: account, expires_at: at}
      end

      %{scope | opts: Keyword.put(scope.opts, :check, probe)}
    end

    assert {:ok, _} = Service.call(login.("account", now + 86_400), check)
    assert {:ok, :changed} = MachineStore.operation({:login_due, source, now}, server: ctx.store)
    assert {:ok, %{"entries" => [%{"subject" => "login.codex"}]}} = Service.call(scope, inbox)

    # Another account in the CLI clears the old account's alert and is ready at once.
    assert {:ok, %{"ready" => true, "state" => "ready"} = agent} =
             Service.call(login.("new", now + 30 * 86_400), check)

    refute Map.has_key?(agent, "account_id")
    assert {:ok, %{"entries" => []}} = Service.call(scope, inbox)
    assert {:ok, :quiet} = MachineStore.operation({:login_due, source, now}, server: ctx.store)

    # The 7-day warning watches the account the CLI is signed in to now.
    assert {:ok, _} = Service.call(login.("new", now + 86_400), check)
    assert {:ok, :changed} = MachineStore.operation({:login_due, source, now}, server: ctx.store)
    assert {:ok, %{"entries" => [%{"subject" => "login.codex"}]}} = Service.call(scope, inbox)
  end

  test "a confirmed sign-out is withdrawn only on a verified check", ctx do
    {scope, hello} = open(ctx, ctx.identity)
    first(scope, hello)
    assert_receive {:discovery, %{vendor: "codex"}}

    assert {:ok, %{"state" => "signed_out"}} =
             Service.call(
               %{
                 scope
                 | opts:
                     Keyword.put(scope.opts, :check, fn v, _ ->
                       %{vendor: v, ready: false, state: :signed_out}
                     end)
               },
               request(scope, "coding_check", %{"agent" => "codex"})
             )

    assert {:ok, %{"entries" => [%{"subject" => "login.codex"}]}} =
             Service.call(scope, request(scope, "coding_inbox"))

    assert {:ok, %{"ready" => true}} =
             Service.call(scope, request(scope, "coding_check", %{"agent" => "codex"}))

    assert {:ok, %{"entries" => []}} = Service.call(scope, request(scope, "coding_inbox"))
  end

  # A run that failed to sign in marks its harness (`Harness.SignIn`), and with no
  # sign-in file to watch only a run or a check that worked takes the mark away.
  test "a check that finds a working login takes the harness's sign-out mark away", ctx do
    {scope, hello} = open(ctx, ctx.identity)
    first(scope, hello)

    for vendor <- ~w(codex claude) do
      mark = %{
        marked_at: ~U[2026-12-01 09:00:00Z],
        run_id: "run-" <> vendor,
        sign_in_file: nil,
        file_stat: nil
      }

      assert :ok = MachineStore.put_mark(vendor, mark, server: ctx.store)
      assert {:ok, _} = Service.call(scope, request(scope, "coding_check", %{"agent" => vendor}))
    end

    # Codex answered with a login that works. Claude Code is not there to answer.
    assert {:ok, marks} = MachineStore.marks(server: ctx.store)
    assert Map.keys(marks) == ["claude"]
  end

  test "one known deadline creates one advisory and a verified recovery removes it", ctx do
    {scope, hello} = open(ctx, ctx.identity)
    first(scope, hello)
    assert_receive {:discovery, %{vendor: "codex"} = source}
    check = request(scope, "coding_check", %{"agent" => "codex"})

    with_expiry = fn at ->
      probe = fn v, _ ->
        %{vendor: v, ready: true, state: :ready, account_id: "account", expires_at: at}
      end

      %{scope | opts: Keyword.put(scope.opts, :check, probe)}
    end

    now = 1_900_000_000
    assert {:ok, _} = Service.call(with_expiry.(now + 8 * 86_400), check)
    assert {:ok, :quiet} = MachineStore.operation({:login_due, source, now}, server: ctx.store)
    inbox = request(scope, "coding_inbox")
    assert {:ok, %{"entries" => []}} = Service.call(scope, inbox)

    assert {:ok, :changed} =
             MachineStore.operation({:login_due, source, now + 86_400}, server: ctx.store)

    assert {:ok, :quiet} =
             MachineStore.operation({:login_due, source, now + 86_401}, server: ctx.store)

    assert {:ok, %{"entries" => [%{"kind" => "login", "subject" => "login.codex"} = notice]}} =
             Service.call(scope, inbox)

    refute inspect(notice) =~ "account"
    assert {:ok, _} = Service.call(with_expiry.(now + 90 * 86_400), check)
    assert {:ok, %{"entries" => []}} = Service.call(scope, inbox)
  end

  # A sign-out is often the moment between two accounts: the app's check
  # reports it, and the sessions stay listed and watched.
  test "a sign-out the app's check finds keeps the profile listed and watched", ctx do
    {scope, hello} = open(ctx, ctx.identity)
    first(scope, hello)
    assert_receive {:discovery, s}
    assert {:ok, %{}} = MachineStore.operation({:catalog, {:progress, s}}, server: ctx.store)

    opts =
      Keyword.put(scope.opts, :check, fn vendor, _ ->
        %{vendor: vendor, ready: false, state: :signed_out}
      end)

    assert {:ok, %{"state" => "signed_out"}} =
             Service.call(
               %{scope | opts: opts},
               request(scope, "coding_check", %{"agent" => "codex"})
             )

    key = {s.home, s.owner, "codex"}
    assert %{^key => _} = Index.status(opts[:index])

    assert {:ok, 0} =
             MachineStore.operation({:catalog, {:page, s, [], nil, :complete}}, server: ctx.store)
  end

  # One discovered session with this title on the scope's own computer.
  defp session(ctx, title) do
    {scope, hello} = open(ctx, ctx.identity)
    first(scope, hello)
    assert_receive {:discovery, s}
    {:ok, record} = Folders.folder(ctx.project, s, ctx.opts)
    fields = %{agent: "codex", native_id: "thread", source: "cli", updated_at: 100}
    row = Map.merge(record, Map.merge(fields, %{holder: "idle", title: title}))
    page = {:catalog, {:page, s, [row], nil, :complete}}
    assert {:ok, 1} = MachineStore.operation(page, server: ctx.store)

    assert {:ok, %{"rows" => [%{"task_id" => id}]}} =
             Service.call(scope, request(scope, "coding_list"))

    {scope, s, id}
  end

  defp changes(scope, cursor),
    do: Service.call(scope, request(scope, "coding_changes", %{"cursor" => cursor}))

  defp retitled(ctx, s, title, natives) do
    {:ok, folder} = Folders.folder(ctx.project, s, ctx.opts)
    fields = %{agent: "codex", source: "cli", updated_at: 100, holder: "idle", title: title}
    rows = for native <- natives, do: Map.merge(folder, Map.put(fields, :native_id, native))
    assert {:ok, _} = MachineStore.operation({:catalog, {:delta, s, rows}}, server: ctx.store)
  end

  test "a list's page and its changes go on over a restart of the engine", ctx do
    {scope, s, id} = session(ctx, "Feature")
    retitled(ctx, s, "Feature", ["thread2", "thread3"])
    page = request(scope, "coding_list", %{"limit" => 1})

    assert {:ok, %{"rows" => [first], "next_cursor" => next, "change_cursor" => cursor}} =
             Service.call(scope, page)

    ctx = restarted(ctx)
    {anew, _} = open(ctx, ctx.identity)
    assert {:ok, %{ids: rest}} = listed(anew, next, [])
    assert length(rest) == 2 and first["task_id"] not in rest and id in [first["task_id"] | rest]

    assert {:ok, %{"rows" => [], "removed" => [], "more" => false}} = changes(anew, cursor)
    retitled(ctx, s, "Orchard", ["thread"])

    assert {:ok, %{"rows" => [%{"task_id" => ^id, "title" => "Orchard"}]} = moved} =
             changes(anew, cursor)

    assert {:ok, %{"rows" => []}} = changes(anew, moved["change_cursor"])

    # Twenty-one moves of fifty rows are more than the 1,024 places kept, in
    # one call: read in one by one, they take a minute on a busy machine.
    retitled(ctx, s, "Pear", for(n <- 1..50, do: "thread#{n}"))
    {:ok, db} = Exqlite.Sqlite3.open(:sys.get_state(ctx.store).path, mode: :readwrite)
    move = "UPDATE coding_tasks SET revision=revision+1;"
    assert :ok = Exqlite.Sqlite3.execute(db, String.duplicate(move, 21))
    :ok = Exqlite.Sqlite3.close(db)
    assert {:error, :stale_page} = changes(anew, cursor)
    {last, _} = open(restarted(ctx), ctx.identity)
    assert {:error, :stale_page} = changes(last, cursor)
  end

  test "a reconnect goes on from the page and the changes the last connection read", ctx do
    {scope, s, id} = session(ctx, "Feature")
    retitled(ctx, s, "Feature", ["thread2"])
    page = request(scope, "coding_list", %{"limit" => 1})
    assert {:ok, %{"next_cursor" => next} = read} = Service.call(scope, page)
    {again, _} = open(ctx, ctx.identity)
    assert {:ok, %{ids: [_]}} = listed(again, next, [])
    retitled(ctx, s, "Orchard", ["thread"])
    assert {:ok, %{"rows" => [%{"task_id" => ^id}]}} = changes(again, read["change_cursor"])

    # Another device's cursor is a place in no list of this one.
    {mac, hello} = open(ctx, %{ctx.identity | client: :desktop, device: "mac"})
    first(mac, hello)
    assert {:error, :stale_page} = changes(mac, read["change_cursor"])
  end

  # The exchange `fixtures/coding_grant.jsonl` shows.
  test "a folder allowed ends the list's cursor, and no changed row tells of it", ctx do
    {scope, _s, id} = session(ctx, "Feature")
    page = fn -> Service.call(scope, request(scope, "coding_list")) end
    assert {:ok, %{"rows" => [locked], "change_cursor" => cursor}} = page.()
    assert locked["restriction"] == "access_required" and "grant" in locked["allowed_actions"]
    folder = %{"folder_id" => locked["folder_id"], "expected_rev" => locked["folder_revision"]}
    grant = request(scope, "coding_grant", Map.put(folder, "action_window", scope.window))
    assert {:ok, %{"approved" => true}} = Service.call(scope, grant)

    assert {:error, :stale_page} = changes(scope, cursor)
    assert {:ok, %{"rows" => [row], "change_cursor" => cursor}} = page.()
    assert row["task_id"] == id and row["revision"] == locked["revision"]
    refute row["restricted"] or "grant" in row["allowed_actions"]
    assert {:ok, %{"rows" => []}} = changes(scope, cursor)
  end

  test "changes hold only while the projects the held rows name are what they were", ctx do
    {scope, s, id} = session(ctx, "Feature")
    page = fn -> Service.call(scope, request(scope, "coding_list")) end
    assert {:ok, %{"rows" => [row]}} = page.()
    folder = %{"folder_id" => row["folder_id"], "expected_rev" => row["folder_revision"]}
    grant = request(scope, "coding_grant", Map.put(folder, "action_window", scope.window))
    assert {:ok, %{"approved" => true, "project_id" => project}} = Service.call(scope, grant)
    assert {:ok, %{"rows" => [row], "change_cursor" => cursor}} = page.()
    assert {:ok, %{"rows" => []}} = changes(scope, cursor)

    # A row change is told with the project as it is named now, and the place
    # after it holds the same projects.
    retitled(ctx, s, "Orchard", ["thread"])
    assert {:ok, %{"rows" => [moved], "change_cursor" => cursor}} = changes(scope, cursor)
    assert moved == %{row | "title" => "Orchard", "revision" => row["revision"] + 1}
    assert {:ok, %{"rows" => []}} = changes(scope, cursor)

    # No row of the computer's changes with a name the home gives.
    name = %{"project_id" => project, "expected_rev" => 1, "label" => "Storefront"}
    rename = request(scope, "coding_project_rename", Map.put(name, "action_window", scope.window))
    assert {:ok, _} = Service.call(scope, rename)
    assert {:error, :stale_page} = changes(scope, cursor)
    assert {:ok, %{"rows" => [renamed], "change_cursor" => cursor}} = page.()
    assert renamed["project_label"] == "Storefront" and moved["project_label"] != "Storefront"
    assert {:ok, %{"rows" => []}} = changes(scope, cursor)
    assert id == renamed["task_id"]
  end

  # The name is the home's, so the computer the request names says nothing of the
  # rows of another one with a folder in the same project.
  test "a project's new name reaches the lists of every computer it is on", ctx do
    registry = :"service_projects_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    more = [computers: fn -> {:ok, [studio()]} end, registry: registry]
    ctx = %{ctx | opts: Keyword.merge(ctx.opts, more)}
    {scope, _, _} = session(ctx, "Feature")
    scope = over_link(scope)
    linked = %{"executor_id" => @linked, "binding_revision" => 1}
    now = %{"action_window" => scope.window}
    continue = Map.merge(linked, Map.put(now, "expected_rev", 0))
    assert {:ok, _} = Service.call(scope, request(scope, "coding_continue", continue))

    [project, project] =
      for {on, id} <- [{%{}, "here"}, {linked, "there"}] do
        page = Service.call(scope, request(scope, "coding_list", on))
        assert {:ok, %{"rows" => [row]}} = page
        folder = %{"folder_id" => row["folder_id"], "expected_rev" => row["folder_revision"]}
        fields = on |> Map.merge(now) |> Map.merge(folder) |> Map.put("request_id", id)
        grant = request(scope, "coding_grant", fields)
        assert {:ok, %{"approved" => true, "project_id" => project}} = Service.call(scope, grant)
        project
      end

    list = request(scope, "coding_list", linked)
    assert {:ok, %{"change_cursor" => cursor}} = Service.call(scope, list)
    {:ok, _} = Registry.register(registry, {:index, scope.home, scope.owner}, :desktop)

    name = %{"project_id" => project, "expected_rev" => 2, "label" => "Storefront"}
    rename = request(scope, "coding_project_rename", Map.merge(now, name))
    assert {:ok, _} = Service.call(scope, rename)
    here = scope.executor_id
    assert_received {:coding_refresh, ^here}
    assert_received {:coding_index, @linked}
    old = request(scope, "coding_changes", Map.put(linked, "cursor", cursor))
    assert {:error, :stale_page} = Service.call(scope, old)
    assert {:ok, %{"rows" => [%{"project_label" => "Storefront"}]}} = Service.call(scope, list)
  end

  # The copies folder is the computer's own, so the owner's words read the
  # same with no media store running and on an app that hands in no files.
  test "history shows a message's files by name, never the block Fermix added", ctx do
    claude = fn
      "claude", _ -> %{vendor: "claude", ready: true, state: :ready, account_id: "account"}
      "codex", _ -> %{vendor: "codex", ready: false, state: :missing}
    end

    config = Path.join(Path.dirname(ctx.project), "claude-config")
    copies = Path.join([Keyword.fetch!(ctx.opts, :home), "mobile", "materialized"])
    id = "70000000-0000-4000-8000-000000000002"
    file = Path.join([config, "projects", "source", id <> ".jsonl"])
    File.mkdir_p!(Path.dirname(file))
    text = "Read the notes\n\nAttached files:\n- notes.txt: #{copies}/t1/notes.txt"
    {:ok, cwd} = PathPolicy.resolve_links(ctx.project)
    line = %{type: "user", uuid: "user-1", sessionId: id, cwd: cwd, message: %{content: text}}
    File.write!(file, Jason.encode!(line) <> "\n")

    opts = Keyword.merge(ctx.opts, check: claude, vendor_opts: [claude_config_dir: config])
    {scope, hello} = open(%{ctx | opts: opts}, ctx.identity)
    first(scope, hello)
    assert_receive {:discovery, %{vendor: "claude"} = s}
    {:ok, record} = Folders.folder(ctx.project, s, opts)
    fields = %{agent: "claude", native_id: id, source: "cli", updated_at: 100, holder: "idle"}
    row = Map.merge(record, Map.put(fields, :source_path, file))

    assert {:ok, 1} =
             MachineStore.operation({:catalog, {:page, s, [row], nil, :complete}},
               server: ctx.store
             )

    assert {:ok, %{"rows" => [task]}} = Service.call(scope, request(scope, "coding_list"))

    grant = %{"folder_id" => task["folder_id"], "expected_rev" => task["folder_revision"]}
    grant = Map.put(grant, "action_window", hello.action_window)

    assert {:ok, %{"approved" => true}} =
             Service.call(scope, request(scope, "coding_grant", grant))

    read = request(scope, "coding_history", %{"task_id" => task["task_id"]})
    assert {:ok, %{"items" => [said]}} = Service.call(scope, read)

    assert %{
             "kind" => "user",
             "text" => "Read the notes",
             "attachments" => [%{"kind" => "file", "name" => "notes.txt"}]
           } = said
  end

  test "a session has a name for a notice exactly while its list shows the session", ctx do
    {scope, s, id} = session(ctx, "Feature")
    names = {:catalog, {:names, s, [id, "unknown"]}}
    assert {:ok, known} = MachineStore.operation(names, server: ctx.store)
    assert %{^id => %{title: "Feature", folder_name: "source", project_id: project}} = known
    assert is_binary(project) and map_size(known) == 1
    assert known[id].state == "idle"
    many = {:catalog, {:names, s, Enum.map(1..51, &"task-#{&1}")}}
    assert {:error, :invalid_field} = MachineStore.operation(many, server: ctx.store)

    revoked = {:catalog, {:revoke, s}}
    assert {:ok, :revoked} = MachineStore.operation(revoked, server: ctx.store)
    assert {:ok, %{"rows" => []}} = Service.call(scope, request(scope, "coding_list"))
    assert {:ok, %{}} == MachineStore.operation(names, server: ctx.store)
  end

  test "a full inbox page names each session, and the longest names fit one Code line", ctx do
    long = String.duplicate("🌿", 160)
    {scope, s, first} = session(ctx, long)
    {:ok, folder} = Folders.folder(ctx.project, s, ctx.opts)
    listed = %{agent: "codex", source: "cli", updated_at: 100, holder: "idle", title: long}
    more = for n <- 2..50, do: Map.merge(folder, Map.put(listed, :native_id, "thread#{n}"))
    assert {:ok, 49} = MachineStore.operation({:catalog, {:delta, s, more}}, server: ctx.store)
    assert {:ok, %{ids: ids}} = listed(scope, nil, [])
    assert first in ids and length(ids) == 50

    for {id, seq} <- Enum.with_index(ids, 1) do
      change = CodeNotices.event(scope, seq, task: id)

      assert {:ok, :accepted} =
               Repo.coding({:change, scope.executor_id, change, nil}, server: scope.repo)
    end

    inbox = request(scope, "coding_inbox")
    assert {:ok, %{"entries" => entries} = page} = Service.call(scope, inbox)
    assert Enum.map(entries, & &1["task_id"]) == Enum.reverse(ids)
    assert Enum.all?(entries, &(&1["title"] == long and &1["folder_name"] == "source"))
    assert {:ok, _} = Protocol.encode_event(%{type: "coding_result", result: page})
  end

  defp listed(scope, cursor, ids) do
    fields = if cursor, do: %{"cursor" => cursor}, else: %{}
    assert {:ok, page} = Service.call(scope, request(scope, "coding_list", fields))
    ids = ids ++ Enum.map(page["rows"], & &1["task_id"])
    if page["next_cursor"], do: listed(scope, page["next_cursor"], ids), else: {:ok, %{ids: ids}}
  end

  test "first use belongs to one device and one target and metadata cannot authorize content",
       ctx do
    {phone, hello} = open(ctx, ctx.identity)
    {mac, other} = open(ctx, %{ctx.identity | client: :desktop, device: "mac"})
    first(phone, hello)
    assert_receive {:discovery, s}
    cwd = Path.join(ctx.project, "Client work")
    File.mkdir_p!(cwd)
    {:ok, record} = Folders.folder(cwd, s, ctx.opts)

    row =
      Map.merge(record, %{
        agent: "codex",
        native_id: "thread",
        source: "cli",
        updated_at: 100,
        holder: "external",
        title: "Feature"
      })

    assert {:ok, 1} =
             MachineStore.operation({:catalog, {:page, s, [row], nil, :complete}},
               server: ctx.store
             )

    assert {:ok, %{"rows" => [task]}} = Service.call(phone, request(phone, "coding_list"))
    assert task["restricted"]
    assert task["restriction"] == "access_required"
    assert task["folder_name"] == "Client work"
    refute inspect(task) =~ ctx.project
    assert task["allowed_actions"] == ~w(grant forget)
    assert task["observed_at"] == 100
    assert task["unread_count"] == 0
    refute Map.has_key?(task, "native_id")
    refute Map.has_key?(task, "account_id")

    assert {:ok,
            %{
              "coverage" => [
                %{"agent" => "codex", "state" => "complete", "observation" => "live"}
              ]
            }} =
             Service.call(phone, request(phone, "coding_list"))

    assert {:error, :continue_required} = Service.call(mac, request(mac, "coding_list"))
    first(mac, other)
    assert {:ok, %{"rows" => [same]}} = Service.call(mac, request(mac, "coding_list"))
    assert same["task_id"] == task["task_id"]
    open_task = request(mac, "coding_open", %{"task_id" => task["task_id"]})
    assert {:error, :access_required} = Service.call(mac, open_task)

    grant =
      request(mac, "coding_grant", %{
        "folder_id" => task["folder_id"],
        "expected_rev" => task["folder_revision"],
        "action_window" => other.action_window
      })

    assert {:ok, %{"approved" => true} = approved} = Service.call(mac, grant)
    assert approved["name"] == task["folder_name"]
    assert approved["folder_revision"] == task["folder_revision"] + 1
    destination = request(phone, "coding_destination", %{"folder_id" => task["folder_id"]})
    assert {:ok, ^approved} = Service.call(phone, destination)

    assert {:ok, %{"task_id" => _, "holder" => "external"} = detail} =
             Service.call(mac, open_task)

    assert detail["folder_id"] == task["folder_id"]
    assert detail["folder_name"] == "Client work"
    assert detail["project_label"] == "source"
    assert detail["restriction"] == "external_writer"
    assert detail["activity"] == "open_elsewhere"
    assert detail["observed_at"] == 100
    assert detail["allowed_actions"] == ~w(open history notify fork)
    refute Map.has_key?(detail, "native_id")
    refute inspect(detail) =~ ctx.project
    assert :ok = Service.revoke(mac.device, mac.opts)
    assert {:error, :continue_required} = Service.call(mac, open_task)
    assert {:ok, %{"rows" => [_]}} = Service.call(phone, request(phone, "coding_list"))
  end
end
