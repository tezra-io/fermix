defmodule FermixCore.Coding.ThirdHarnessLinkTest do
  @moduledoc """
  A linked computer that has a harness beside the first two, and what its home hears of it.
  Both ends are the real ones, with JSON between them as on the link, but for the home or the
  computer that still runs engine 0.23.0 (`Released`).
  """
  use ExUnit.Case, async: true

  alias FermixCore.Coding.AppWords
  alias FermixCore.Coding.Executor.AccountCheck
  alias FermixCore.Coding.Executor.AgentFacts
  alias FermixCore.Coding.Executor.Commands
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.LimitsReached
  alias FermixCore.Coding.Executor.Link
  alias FermixCore.Coding.Executor.Shown
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Home.Route
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Home.Sync
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Journal
  alias FermixCore.Computers.Capabilities.Coding
  alias FermixCore.Computers.Facts
  alias FermixCore.Computers.Offers
  alias FermixCore.Computers.Outcome
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Home.DesktopLink
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.ChalkHarness
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.PaperHarness
  alias FermixTestSupport.SafeRm
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]

  @device "6f1e2d3c-4b5a-4968-8778-695a4b3c2d1e"
  @phone %{device: "phone", client: :phone, role: :primary, caller: :independent, owner: "main"}
  # What an app says of itself that starts a session of any harness and draws what is left.
  @draws [every_harness: true, draws_usage: true]

  defmodule Released do
    @moduledoc """
    The home's side of a Code link as engine 0.23.0 shipped it: what it reads of an offer
    (`Computers.Offers`, `Executor.Link`), what it sends with a request (`Home.Route`), and
    which changes it takes in (`Home.Sync`, `Memory.Repo.CodingNotices`). Of a computer's side,
    what it offers and what it takes of a request (`Computers.Capabilities.Coding`). Each check
    is that engine's own, so none may be brought up to date with this one's.
    """
    alias FermixCore.Coding.Protocol

    @fields ~w(home seq event_id owner kind task_id turn_id subject revision outcome agent at recap)a
    @most 9_007_199_254_740_991
    @words ~w(home actor stream client device peer_id project_grant request)
    @offered ~w(id state sentence detail helper roots home)

    # What a computer of it sends in place of this engine's `payload`.
    def offer(payload) do
      %{"offers" => items} = offers = Jason.decode!(payload)
      Jason.encode!(%{offers | "offers" => Enum.map(items, &Map.take(&1, @offered))})
    end

    # A request with any word beside these is refused there, whatever the word.
    def takes?(args),
      do: map_size(args) == length(@words) and Enum.all?(@words, &(&1 in Map.keys(args)))

    def offers(payload) do
      %{"v" => 1, "offers" => items} = Jason.decode!(payload)

      for %{"id" => id, "state" => state} = item <- items do
        detail = Map.get(item, "detail")
        true = is_nil(detail) or byte_size(detail) in 1..64
        known = Map.new(~w(sentence helper roots home), &{&1, Map.get(item, &1)})
        Map.merge(known, %{"id" => id, "state" => state, "detail" => detail})
      end
    end

    def target(offers) do
      %{"state" => "on", "detail" => data} = Enum.find(offers, &(&1["id"] == "coding"))
      form = ~r/\A2\.(ex_[a-f0-9]{32})\.([1-9][0-9]{0,14})\.([012])([012])\z/

      case Regex.run(form, data) do
        [_, id, rev, a, b] ->
          agents = for {v, code} <- [{"codex", a}, {"claude", b}], do: {v, state(code)}
          %{executor_id: id, binding_revision: String.to_integer(rev), agents: agents}

        _ ->
          :unsupported
      end
    end

    defp state(code),
      do: Map.fetch!(%{"0" => :missing, "1" => :unverified, "2" => :login_found}, code)

    # Of what a computer says between two answers, what its `Home.Sync` tells an app. It passes
    # over a kind that it has no word for.
    def heard(signals) when length(signals) <= 33,
      do: for(%{"kind" => k} <- signals, k in ~w(progress tail activity options index), do: k)

    # An answer that has a result is the app's as it came. Nobody there reads what it says of
    # a harness, and the receipt of a request it records keeps fields of its own alone.
    def answer(%{"result" => view}) when is_map(view), do: {:ok, view}

    def args(home, peer, req) do
      sent = %{"home" => home, "actor" => "a", "stream" => "s", "device" => "phone"}

      Map.merge(sent, %{
        "peer_id" => peer,
        "client" => "phone",
        "project_grant" => nil,
        "request" => req
      })
    end

    # `taken` is the number of the last change the home holds, and what it holds of them.
    def commit({last, kept}, home, events) do
      Enum.reduce_while(events, {:ok, {last, kept}}, fn e, {:ok, {last, kept}} ->
        change = Map.new(@fields, &{&1, e[Atom.to_string(&1)]})
        digest = Protocol.digest(Map.drop(change, [:seq, :event_id]))

        with true <- change.home == home and change.event_id == digest and valid_event?(change),
             true <- change.seq == last + 1 || {:change_gap, last + 1},
             {:ok, kept} <- apply_change(change, kept) do
          {:cont, {:ok, {change.seq, kept}}}
        else
          false -> {:halt, {:error, :invalid_change}}
          {:change_gap, _} = gap -> {:halt, {:error, gap}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end

    defp valid_event?(e) do
      e.seq in 1..@most and e.revision in 1..@most and
        e.kind in ~w(request resolved result forgotten login login_cleared recap) and
        (e.kind in ~w(forgotten recap) or is_binary(e.turn_id)) and
        Enum.all?([e.task_id, e.subject], &is_binary/1) and
        (e.kind not in ~w(result request login recap) or
           (e.agent in ~w(codex claude) and e.at in 0..@most))
    end

    defp apply_change(%{kind: "result", outcome: outcome} = e, kept)
         when outcome in ~w(completed interrupted failed unknown),
         do: {:ok, kept ++ [{"result", e.task_id}]}

    defp apply_change(%{kind: kind, subject: subject} = e, kept)
         when kind in ~w(login login_cleared) and subject in ~w(login.codex login.claude),
         do: {:ok, kept ++ [{kind, e.task_id}]}

    defp apply_change(%{kind: kind} = e, kept) when kind in ~w(recap request),
      do: {:ok, kept ++ [{kind, e.task_id}]}

    # They end what the home has of that session or question, which is nothing here.
    defp apply_change(%{kind: kind, task_id: id}, kept) when kind in ~w(forgotten resolved),
      do: {:ok, Enum.reject(kept, &match?({_, ^id}, &1))}

    defp apply_change(_event, _kept), do: {:error, :invalid_change}
  end

  setup do
    root = SafeRm.make_tmp_dir!("third-harness-link")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    store = CodingStore.start!()
    :ok = linked(root)
    tasks = start_supervised!(Task.Supervisor)
    index = index!(store)
    found = fn v, _ -> %{vendor: v, state: :login_found, ready: false, recovery: :host} end
    check = fn v, _ -> %{vendor: v, state: :ready, ready: true, account_id: "account"} end

    coding = [
      store: store,
      index: index,
      task_supervisor: tasks,
      harnesses: [Harness.Codex, Harness.Claude, PaperHarness],
      passive: found,
      check: check,
      account_check: start_supervised!({AccountCheck, name: nil}),
      agent_facts: start_supervised!({AgentFacts, name: nil}),
      vendor_opts: [
        home: root,
        codex_home: root,
        claude_config_dir: root,
        find_executable: fn _ -> nil end
      ],
      enabled?: fn -> true end,
      total_memory_bytes: 8_589_934_592
    ]

    more = [registry: registry!(:there)] ++ CodingDriver.listening() ++ CodingDriver.usage()
    %{root: root, store: store, clients: registry!(:here), coding: coding ++ more}
  end

  # What a computer knows of its harnesses' sessions: none, and it looks for none.
  defp index!(store) do
    index =
      {Index,
       name: nil,
       store: store,
       enabled?: fn -> true end,
       watch: fn _ -> {:ok, []} end,
       profile_mark: fn _ -> :fixture end,
       scan: fn _, _, _ -> {:ok, %{changed: 0, cursor: nil}} end}

    start_supervised!(Supervisor.child_spec(index, id: make_ref()))
  end

  # Whom one end tells of a change.
  defp registry!(end_of_link) do
    name = :"third_harness_#{end_of_link}_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: name}, id: end_of_link)
    name
  end

  describe "a home of this engine" do
    setup ctx, do: home!(ctx)

    test "is told of a linked computer's third harness, and knows it by its name", ctx do
      {s, hello} = opened(ctx, every_harness: true)
      assert %{agents: agents, name: "Studio"} = List.last(hello.targets)

      assert Enum.map(agents, &{&1.vendor, &1.label, &1.state, &1.ready}) == [
               {"codex", "Codex", :login_found, false},
               {"claude", "Claude Code", :login_found, false},
               {"paper", "Paper Harness", :login_found, false}
             ]

      assert %{"agents" => checked} = continue!(s, hello)
      assert Enum.map(checked, & &1["vendor"]) == ~w(claude codex paper)
    end

    # It says so itself, as it does a harness's name to show, so the two words are on no link:
    # a computer of an older engine is told of no differently, and sends none to an older home.
    test "says what a harness there takes none of, which its computer does not", ctx do
      {s, hello} = opened(ctx, every_harness: true)
      none = %{"attachments" => false, "rename" => false}
      assert [%{}, %{}, paper] = agents = json(List.last(hello.targets).agents)
      assert Map.take(paper, ["attachments", "rename"]) == none
      for agent <- agents -- [paper], do: assert(Map.take(agent, Map.keys(none)) == %{})
      assert offered(ctx) == [%{"vendor" => "paper", "state" => "login_found"}]

      assert %{"agents" => [%{}, %{}, checked] = agents} = continue!(s, hello)
      assert %{"vendor" => "paper", "attachments" => false, "rename" => false} = checked
      assert_received {:answered, %{"result" => %{"agents" => sent}}}
      assert sent == Enum.map(agents, &Map.drop(&1, Map.keys(none)))
    end

    # A home asks for none but those it knows. What it hears of another is its computer's word.
    test "passes on what a computer says of a harness it has never heard of", ctx do
      {s, hello} = opened(ctx, every_harness: true)
      continue!(s, hello)

      there =
        hello.targets |> List.last() |> Map.take([:executor_id, :binding_revision]) |> json()

      agent = %{"vendor" => "marble", "state" => "ready", "ready" => true}
      view = %{"executor_id" => there["executor_id"], "agents" => [agent]}
      told = %Outcome{status: :ok, computer: @device, result: %{"result" => view}}
      opts = Keyword.put(s.opts, :invoke, fn _, _, _, _, _, _ -> {:ok, told} end)
      ask = request(s, "refresh", there)
      assert {:ok, %{"agents" => [^agent]}} = Service.call(%{s | opts: opts}, ask)
    end

    # They are made on that computer, and no other knows them.
    test "shows what a harness there said as it refused to run", ctx do
      {s, hello} = ctx |> refusing("Update it.") |> opened([])
      assert %{"agents" => [claude, codex]} = continue!(s, hello)

      assert %{"vendor" => "codex", "state" => "unverified", "vendor_message" => "Update it."} =
               codex

      refute is_map_key(claude, "vendor_message")

      there =
        hello.targets |> List.last() |> Map.take([:executor_id, :binding_revision]) |> json()

      assert {:ok, %{"agents" => [^claude, ^codex]}} =
               Service.call(s, request(s, "refresh", there))

      check = request(s, "check", Map.put(there, "agent", "codex"))
      assert {:ok, ^codex} = Service.call(s, check)
    end

    # One of engine 0.23.0 sends the same answer without the words, for it has none.
    test "says nothing more of a refused check than an older computer does", ctx do
      {s, hello} = ctx |> refusing(nil) |> opened([])
      assert %{"agents" => [_claude, codex]} = continue!(s, hello)
      assert codex == %{"vendor" => "codex", "state" => "unverified", "ready" => false}
    end

    # An account is signed in where its harness runs, so each computer asks its own.
    test "shows what is left of each plan as the computer it is signed in to says", ctx do
      ctx = planned(ctx, 41)
      {s, hello} = opened(ctx, @draws ++ at_home(ctx, 12))

      for {computer, share} <- Enum.zip(hello.targets, [12, 41]) do
        every = Map.new(~w(claude codex paper), &{&1, share})
        assert s |> continue!(%{targets: [computer]}) |> used() == every
        assert {:ok, view} = Service.call(s, request(s, "refresh", target(computer)))
        assert used(view) == every
        check = request(s, "check", Map.put(target(computer), "agent", "paper"))
        assert {:ok, agent} = Service.call(s, check)
        assert used(%{"agents" => [agent]}) == %{"paper" => share}
      end
    end

    test "shows none for a computer that is away, whatever it said before", ctx do
      {s, hello} = ctx |> planned(41) |> opened(@draws)
      assert %{"paper" => 41} = s |> continue!(hello) |> used()
      assert {:ok, [studio]} = s.opts[:computers].()
      off = fn -> {:ok, [%{studio | connected: false}]} end
      s = %{s | opts: Keyword.put(s.opts, :computers, off)}
      assert {:ok, _scope, %{targets: [_own, %{online: false} = away]}} = Service.targets(s)
      refute Enum.any?(away.agents, &is_map_key(&1, :usage))

      for {ask, more} <- [{"refresh", %{}}, {"check", %{"agent" => "paper"}}] do
        sent = request(s, ask, Map.merge(target(away), more))
        assert {:error, _reason} = Service.call(s, sent)
      end
    end

    test "shows it beside the choices of a harness there too", ctx do
      ctx = ctx |> choices() |> planned(41, %{label: "Crane", names: ["crane"]})
      {s, hello} = opened(ctx, @draws)
      continue!(s, hello)
      view = options!(ctx, listed!(ctx, s, List.last(hello.targets)))
      assert %{"models" => [%{"id" => crane}], "usage" => %{"limits" => [limit]}} = view
      assert %{"model" => "Crane", "model_ids" => [^crane], "used" => 41} = limit
    end

    test "shows fast mode of a model there to an app that draws it, and to no other", ctx do
      ctx = choices(ctx, %{fast: %{note: "Twice as quick"}})
      {s, hello} = opened(ctx, every_harness: true, draws_fast: true)
      continue!(s, hello)
      there = listed!(ctx, s, List.last(hello.targets))
      view = options!(ctx, there)
      assert %{"models" => [%{"fast" => %{"note" => "Twice as quick"}}], "fast" => false} = view
      silent = %{there | opts: Keyword.delete(there.opts, :draws_fast)}
      assert %{"models" => [row]} = quiet = options!(ctx, silent)
      for said <- [quiet, row], do: refute(is_map_key(said, "fast"))
      assert quiet["policy_revision"] == view["policy_revision"]
      assert [%{}, %{"fast_v" => 1} | _] = sent = sent_args()
      refute is_map_key(hd(sent), "fast_v") or Enum.any?(sent, &is_map_key(&1, "usage_v"))
    end

    # Its home says how a harness is asked, and its computer which session can be now.
    test "offers to shorten a session there to an app that can ask, and to no other", ctx do
      {s, hello} = opened(ctx, every_harness: true, draws_compact: true)
      assert [codex, claude, paper] = json(List.last(hello.targets).agents)
      assert {codex["compact"], claude["compact"]} == {%{"words" => false}, %{"words" => true}}
      refute is_map_key(paper, "compact")
      assert %{"agents" => checked} = continue!(s, hello)
      assert [%{"words" => true}, %{"words" => false}, nil] = Enum.map(checked, & &1["compact"])
      assert_received {:answered, %{"result" => %{"agents" => sent}}}
      for agent <- sent, do: refute(is_map_key(agent, "compact"))

      there = listed!(ctx, s, List.last(hello.targets))
      closed!(ctx)
      silent = %{there | opts: Keyword.delete(there.opts, :draws_compact)}
      assert offered_to(there) == %{"claude" => true, "paper" => false}
      assert offered_to(silent) == %{"claude" => false, "paper" => false}
      # The newest first: a list and two openings for each of the two apps.
      assert [nil, nil, nil, 1, 1, 1 | _] = Enum.map(sent_args(), & &1["compact_v"])
    end

    # It is asked there, so its home offers it only of a computer that takes the question.
    test "lists the commands of a harness there to an app that offers them, and to no other",
         ctx do
      ctx = commanded(ctx)
      {s, hello} = opened(ctx, every_harness: true, draws_commands: true)
      listing = fn agents -> Enum.map(agents, & &1["commands"]) end
      assert [true, true, nil] = listing.(json(List.last(hello.targets).agents))
      assert %{"agents" => checked} = continue!(s, hello)
      assert [true, true, nil] = listing.(checked)
      assert_received {:answered, %{"result" => %{"agents" => sent}}}
      assert [nil, nil, nil] = listing.(sent)

      there = listed!(ctx, s, List.last(hello.targets))
      assert {:ok, %{"commands" => [entry]}} = commands(ctx, there, "claude")
      assert %{"name" => "crane", "insert" => "/crane ", "kind" => "skill"} = entry
      refute is_map_key(entry, "path")
      assert {:error, {:linked, "unsupported_operation"}} = commands(ctx, there, "paper")
      assert [1, 1, 1] = Enum.map(sent_args(), & &1["commands_v"])

      {_s, %{targets: targets}} = opened(ctx, every_harness: true)
      assert [nil, nil, nil] = listing.(json(List.last(targets).agents))

      older =
        ctx
        |> Map.put(:older, true)
        |> put_in([:coding, :harnesses], [Harness.Codex, Harness.Claude])

      {_s, %{targets: targets}} = opened(older, every_harness: true, draws_commands: true)
      assert [nil, nil] = listing.(json(List.last(targets).agents))
    end

    test "lets a session there work in more folders for an app that shows them, and no other",
         ctx do
      {s, hello} = opened(ctx, every_harness: true, draws_folders: true)
      listing = fn agents -> Enum.map(agents, & &1["folders"]) end

      assert [%{"remove" => true}, %{"remove" => true}, nil] =
               listing.(json(List.last(hello.targets).agents))

      assert %{"agents" => checked} = continue!(s, hello)
      assert [%{"remove" => true}, %{"remove" => true}, nil] = listing.(checked)
      there = listed!(ctx, s, List.last(hello.targets))
      closed!(ctx)
      assert folders_of(there, "claude") == []
      assert folders_of(there, "paper") == nil
      silent = %{there | opts: Keyword.delete(there.opts, :draws_folders)}
      assert folders_of(silent, "claude") == nil

      # What stands against one of them is said as this computer says it of its own, with its
      # handle. A harness that takes none has no folder to name.
      beside = SafeRm.make_tmp_dir!("third-harness-shelves")
      on_exit(fn -> SafeRm.rm_rf!(beside) end)
      assert {:ok, shelves} = Folders.folder(beside, there, ctx.coding)
      machine = &MachineStore.operation({:catalog, &1}, server: ctx.store)
      assert {:ok, sources} = machine.(:sources)
      assert {:ok, [_]} = machine.({:folders, hd(sources), [shelves]})
      list = %{"extra_folders" => [shelves.folder_id]}
      assert {:error, reason} = sent(there, "claude", list)
      closed = {:extra_folder, :access_required, shelves.folder_id}
      assert Protocol.error("r", reason) == Protocol.error("r", closed)
      assert %{folder_id: _, code: "access_required"} = Protocol.error("r", reason)
      assert {:error, reason} = sent(there, "paper", list)
      assert Protocol.error("r", reason) == Protocol.error("r", :folders_unavailable)

      # A computer of an older engine has none of it, and its home says so.
      older =
        ctx
        |> Map.put(:older, true)
        |> put_in([:coding, :harnesses], [Harness.Codex, Harness.Claude])

      {_s, %{targets: targets}} = opened(older, every_harness: true, draws_folders: true)
      assert [nil, nil] = listing.(json(List.last(targets).agents))
    end

    test "says whose sessions there can go back to an earlier message, where that computer can",
         ctx do
      {s, hello} = opened(ctx, every_harness: true, draws_rewind: true)
      listing = fn agents -> Enum.map(agents, & &1["rewind"]) end

      assert [%{"files" => _}, %{"files" => _}, nil] =
               listing.(json(List.last(hello.targets).agents))

      assert %{"agents" => checked} = continue!(s, hello)
      assert [%{"files" => _}, %{"files" => _}, nil] = listing.(checked)
      {_s, %{targets: targets}} = opened(ctx, every_harness: true)
      assert [nil, nil, nil] = listing.(json(List.last(targets).agents))

      # A computer of an older engine would refuse a message that names one.
      older =
        ctx
        |> Map.put(:older, true)
        |> put_in([:coding, :harnesses], [Harness.Codex, Harness.Claude])

      {_s, %{targets: targets}} = opened(older, every_harness: true, draws_rewind: true)
      assert [nil, nil] = listing.(json(List.last(targets).agents))
    end

    test "says whose sessions there can be given a goal, where that computer can", ctx do
      {s, hello} = opened(ctx, every_harness: true, draws_goal: true)
      listing = fn agents -> for %{"goal" => true} = agent <- agents, do: agent["vendor"] end
      assert ["codex"] = listing.(json(List.last(hello.targets).agents))
      assert %{"agents" => checked} = continue!(s, hello)
      assert ["codex"] = listing.(checked)
      {_s, %{targets: targets}} = opened(ctx, every_harness: true)
      assert [] = listing.(json(List.last(targets).agents))

      # A computer of an older engine would refuse a message that is one.
      older =
        ctx
        |> Map.put(:older, true)
        |> put_in([:coding, :harnesses], [Harness.Codex, Harness.Claude])

      {_s, %{targets: targets}} = opened(older, every_harness: true, draws_goal: true)
      assert [] = listing.(json(List.last(targets).agents))
    end

    # Its folder waits for its owner's approval, and what an app is told goes by that app's word.
    test "shows a run's session there that waits to an app that can show it, and to no other",
         ctx do
      {s, hello} = opened(ctx, every_harness: true, draws_runs: true)
      continue!(s, hello)
      there = listed!(ctx, s, List.last(hello.targets))
      closed!(ctx)
      id = of_a_chat!(ctx, there, "claude")
      sent_args()
      assert %{"restriction" => "access_required", "started_by" => "chat"} = row = row(there, id)
      assert row["allowed_actions"] == ~w(open grant forget)
      assert looked(there, id) == ["open", "details", "live", "cancel"]
      assert [1, 1, 1, 1, 1] = Enum.map(sent_args(), & &1["runs_v"])

      silent = %{there | opts: Keyword.delete(there.opts, :draws_runs)}
      shut = %{row | "allowed_actions" => ~w(grant forget)}
      assert row(silent, id) == shut
      assert looked(silent, id) == []
      assert [nil, nil, nil, nil, nil] = Enum.map(sent_args(), & &1["runs_v"])

      # A computer of an older engine would refuse a request with the word, so its home sends it
      # none, and `opened/2` holds every request of it to what that engine took.
      older =
        ctx
        |> Map.put(:older, true)
        |> put_in([:coding, :harnesses], [Harness.Codex, Harness.Claude])

      {s, %{targets: targets}} = opened(older, every_harness: true, draws_runs: true)
      assert {:ok, there} = Route.select(s, List.last(targets).executor_id)
      assert row(there, id) == shut
      assert looked(there, id) == []
    end

    # The words of one request are its own app's, so another's brings nothing here.
    test "has no harness there asked for an app that draws no plan, and waits for none", ctx do
      ctx = ctx |> choices() |> unanswered()
      {s, hello} = opened(ctx, every_harness: true)
      there = hello.targets |> List.last() |> target()
      assert %{"agents" => agents} = continue!(s, hello)
      assert {:ok, %{"agents" => ^agents}} = Service.call(s, request(s, "refresh", there))
      check = request(s, "check", Map.put(there, "agent", "paper"))
      assert {:ok, agent} = Service.call(s, check)
      view = options!(ctx, listed!(ctx, s, List.last(hello.targets)))
      assert %{"models" => [%{}]} = view
      for said <- [agent, view | agents], do: refute(is_map_key(said, "usage"))
      assert [_, _, _, _ | _] = sent = sent_args()
      for args <- sent, do: refute(is_map_key(args, "usage_v"))
      unasked!(ctx)
    end

    # The app said it, and this computer would refuse a request that says it too.
    test "sends an older computer no word on usage, and has its answer without", ctx do
      ctx = ctx |> unanswered() |> Map.put(:older, true)
      ctx = put_in(ctx.coding[:harnesses], [Harness.Codex, Harness.Claude])
      {s, hello} = opened(ctx, @draws)
      there = hello.targets |> List.last() |> target()
      assert %{"agents" => [%{}, %{}] = agents} = continue!(s, hello)
      assert {:ok, %{"agents" => ^agents}} = Service.call(s, request(s, "refresh", there))
      check = request(s, "check", Map.put(there, "agent", "codex"))
      assert {:ok, agent} = Service.call(s, check)
      for said <- [agent | agents], do: refute(is_map_key(said, "usage"))
      assert length(sent_args()) >= 3
      unasked!(ctx)
    end

    # Each change once, with the numbers, and the last with none: that account is gone.
    test "is told what is left there as it changes, and when nothing is held", ctx do
      signed_in = start_supervised!({Agent, fn -> {signed_in(%{billing: :subscription}), 41} end})
      left = fn _vendor, _opts -> {:ok, [week(Agent.get(signed_in, &elem(&1, 1)), nil)]} end
      check = fn vendor, opts -> Agent.get(signed_in, &elem(&1, 0)).(vendor, opts) end
      ctx = update_in(ctx.coding, &Keyword.merge(&1, [check: check] ++ CodingDriver.usage(left)))
      {s, hello} = opened(ctx, @draws)
      assert %{"paper" => 41} = s |> continue!(hello) |> used()
      assert {:ok, there} = Route.select(s, List.last(hello.targets).executor_id)
      assert {:ok, 0, rev, false} = Sync.follow(there, nil)

      # An app of the home hears what its computers say from here on.
      {:ok, _} = Registry.register(ctx.clients, {:index, s.home, "main"}, :desktop)
      id = there.executor_id
      paper = hello.targets |> List.last() |> target() |> Map.put("agent", "paper")
      again = fn -> Service.call(s, request(s, "check", paper)) end

      :ok = Agent.update(signed_in, &put_elem(&1, 1, 58))
      assert {:ok, %{"usage" => told}} = again.()
      assert {:ok, 0, rev, false} = Sync.follow(there, rev)
      assert_received {:coding_usage, ^id, "paper", ^told}
      assert %{"state" => "read", "limits" => [%{"used" => 58, "length" => "Week"}]} = told

      # The same numbers again are no change.
      assert {:ok, %{"usage" => _}} = again.()
      away = fn vendor, _opts -> %{vendor: vendor, state: :login_required, ready: false} end
      :ok = Agent.update(signed_in, &put_elem(&1, 0, away))
      assert {:ok, gone} = again.()
      refute is_map_key(gone, "usage")
      assert {:ok, 0, _rev, false} = Sync.follow(there, rev)
      assert_received {:coding_usage, ^id, "paper", nil}
      refute_received {:coding_usage, _, _, _}
    end

    test "tells it to an app that knows the first two only as those two", ctx do
      {s, hello} = opened(ctx, [])
      assert Enum.map(List.last(hello.targets).agents, & &1.vendor) == ~w(codex claude)
      assert %{"agents" => checked} = continue!(s, hello)
      assert Enum.map(checked, & &1["vendor"]) == ~w(claude codex)
    end

    test "takes in the changes of its sessions", ctx do
      {s, hello} = opened(ctx, every_harness: true)
      continue!(s, hello)
      say(ctx, s.home, changes())
      assert {:ok, there} = Route.select(s, List.last(hello.targets).executor_id)
      assert {:ok, 7, _rev, false} = Sync.follow(there, nil)
      assert {:ok, 0, _rev, false} = Sync.follow(there, nil)

      asked = %{"executor_id" => there.executor_id, "binding_revision" => there.binding_revision}
      assert {:ok, %{"entries" => entries}} = Service.call(s, request(s, "inbox", asked))
      told = for %{"task_id" => id, "agent" => agent} <- entries, do: {id, agent}

      assert Enum.sort(told) == [
               {"c1", "claude"},
               {"p1", "paper"},
               {"p2", "paper"},
               {"x1", "codex"}
             ]
    end

    # A computer's words are its own: the home takes one it would say itself, and no other.
    test "says of a session that no copy can be made of what its computer says", ctx do
      {s, hello} = opened(ctx, every_harness: true)
      continue!(s, hello)
      there = listed!(ctx, s, List.last(hello.targets))
      closed = "This session is open in a terminal. Close it there to continue here. "

      assert {:error, why} = sent(there, "paper")
      assert %{code: "held_elsewhere", message: ^closed <> _} = Protocol.error("r", why)
      assert {:error, why} = sent(there, "claude")
      assert %{code: "held_elsewhere", message: fork} = Protocol.error("r", why)
      assert fork =~ "Fork it, or close it there"

      for {answer, message} <- [
            {%{"error" => "held_elsewhere"}, fork},
            {%{"error" => "held_elsewhere", "message" => "Run this on your computer."}, fork},
            {%{"error" => "held_elsewhere", "message" => %{"text" => closed}}, fork}
          ] do
        told = %Outcome{status: :ok, computer: @device, result: answer}
        opts = Keyword.put(there.opts, :invoke, fn _, _, _, _, _, _ -> {:ok, told} end)
        assert {:error, why} = Route.call(%{there | opts: opts}, turn(there, "t", 1))
        assert %{code: "held_elsewhere", message: ^message} = Protocol.error("r", why)
      end
    end

    test "says of one that may be open there what its computer says", ctx do
      ctx = update_in(ctx.coding[:harnesses], &(&1 ++ [ChalkHarness]))
      {s, hello} = opened(ctx, every_harness: true)
      continue!(s, hello)
      there = listed!(ctx, s, List.last(hello.targets))
      machine = &MachineStore.operation({:catalog, &1}, server: ctx.store)
      assert {:ok, sources} = machine.(:sources)
      chalk = Enum.find(sources, &(&1.vendor == "chalk"))
      assert :ok = Shown.take(chalk, {%{}, System.os_time(:second) + 1}, ctx.store, nil)

      assert {:ok, %{"rows" => rows}} = Route.call(there, request(there, "list"))
      assert %{"restriction" => "hold_unknown"} = Enum.find(rows, &(&1["title"] == "chalk"))
      said = "started outside Fermix and may still be open in Chalk Harness. Fork it"
      assert {:error, why} = sent(there, "chalk")
      assert %{code: "hold_unknown", message: message} = Protocol.error("r", why)
      assert message =~ said

      # Of a harness this home has never heard of, only the code speaks.
      for words <- [String.replace(message, "Chalk", "Marble"), nil] do
        answer = %{"error" => "hold_unknown", "message" => words}
        told = %Outcome{status: :ok, computer: @device, result: answer}
        opts = Keyword.put(there.opts, :invoke, fn _, _, _, _, _, _ -> {:ok, told} end)
        assert {:error, why} = Route.call(%{there | opts: opts}, turn(there, "t", 1))
        assert %{code: "hold_unknown", message: general} = Protocol.error("r", why)
        assert general =~ "may still be open there"
      end
    end

    # A computer from before a folder's project was known sends the four fields alone.
    test "passes on what a row says of its folder, with the folder's project and without", ctx do
      {s, hello} = opened(ctx, every_harness: true)
      continue!(s, hello)
      target = List.last(hello.targets)
      listed!(ctx, s, target)
      bound = target |> Map.take([:executor_id, :binding_revision]) |> json()
      shown = fn -> Service.call(s, request(s, "list", bound)) end
      assert {:ok, %{"rows" => [%{"git" => nil, "task_id" => id} | _]}} = shown.()

      machine = &MachineStore.operation({:catalog, &1}, server: ctx.store)
      assert {:ok, [source | _]} = machine.(:sources)
      git = %{branch: "main", commit: "41d0b7e", changed: 1, worktree: nil}

      for git <- [git, Map.put(git, :repository, "github.com/harbor-lab/ledger-api")] do
        assert {:ok, :changed} = machine.({:git, source, id, git})
        assert {:ok, %{"rows" => rows}} = shown.()
        assert Enum.find(rows, &(&1["task_id"] == id))["git"] == json(git)
      end
    end

    # The words are the harness's own, so no other computer knows them.
    test "shows why a harness there stopped, in the words its computer kept", ctx do
      {s, hello} = opened(ctx, every_harness: true)
      continue!(s, hello)
      there = listed!(ctx, s, List.last(hello.targets))
      assert {:ok, %{"rows" => rows}} = Route.call(there, request(there, "list"))
      %{"task_id" => id} = Enum.find(rows, &(&1["title"] == "paper"))
      words = "This fold is too old. Buy new paper, then fold again."
      failed!(ctx, id, "incomplete_result", words)

      ask = &Route.call(there, request(there, &1, %{"task_id" => id}))
      assert {:ok, %{"turns" => [turn]}} = ask.("details")
      assert {:ok, view} = ask.("open")

      for said <- [turn, view],
          do: assert(%{"failure" => "incomplete_result", "vendor_message" => ^words} = said)
    end

    # It names none until its harness has said, and a computer of an older engine never does.
    test "shows which limit a turn there ran into, once its harness has said", ctx do
      ctx = spent(ctx)
      {s, hello} = opened(ctx, every_harness: true)
      continue!(s, hello)
      there = listed!(ctx, s, List.last(hello.targets))
      assert {:ok, %{"rows" => rows}} = Route.call(there, request(there, "list"))
      %{"task_id" => id} = Enum.find(rows, &(&1["title"] == "paper"))
      failed!(ctx, id, "quota", "No paper is left this week.")
      {:ok, _} = Registry.register(ctx.clients, {:index, s.home, "main"}, :desktop)
      assert {:ok, 0, rev, false} = Sync.follow(there, nil)
      assert_received {:coding_index, computer}

      ask = &Route.call(there, request(there, &1, %{"task_id" => id}))
      assert {:ok, %{"turns" => [turn]}} = ask.("details")
      assert {:ok, view} = ask.("open")
      for said <- [turn, view], do: refute(is_map_key(said, "limits_reached"))

      refused!(ctx, s.home, id, "paper")
      assert {:ok, 0, _rev, false} = Sync.follow(there, rev)
      assert_received {:coding_index, ^computer}
      assert {:ok, %{"turns" => [named]}} = ask.("details")
      assert named == Map.put(turn, "limits_reached", told())
      assert {:ok, now} = ask.("open")
      assert now == Map.put(view, "limits_reached", told())
    end

    # An older computer refuses a request with a field it does not know.
    test "says which harnesses it knows only to a computer that offers more than the two", ctx do
      ctx = put_in(ctx.coding[:harnesses], [Harness.Codex, Harness.Claude])
      {s, hello} = opened(ctx, every_harness: true)
      assert Enum.map(List.last(hello.targets).agents, & &1.vendor) == ~w(codex claude)
      continue!(s, hello)
      assert_received {:asked, args}
      assert Enum.sort(Map.keys(args)) == Enum.sort(Map.keys(Released.args("h", "p", %{})))
    end
  end

  test "a request with an app's word that is not this version's is refused" do
    type = "coding_refresh"
    bound = %{"type" => type, "executor_id" => "studio", "binding_revision" => 1}
    args = Released.args("home", @device, Map.merge(asked(type), bound))
    op = Coding.operation(type)
    assert Released.takes?(args)
    assert Coding.validate(op, args) == :ok
    every = Map.new(AppWords.names(), &{&1, 1})
    assert Coding.validate(op, args |> Map.merge(every) |> Map.put("knows", ["codex"])) == :ok

    for word <- AppWords.names() do
      refute Released.takes?(Map.put(args, word, 1))
      assert Coding.validate(op, Map.put(args, word, 1)) == :ok

      for odd <- [2, 0, "1", true, %{}],
          do: assert({:error, _} = Coding.validate(op, Map.put(args, word, odd)))
    end
  end

  # What a home says of them comes over the link, so it is held to its form.
  test "a request whose word on the harnesses its home knows is no list of names is refused" do
    type = "coding_refresh"
    bound = %{"type" => type, "executor_id" => "studio", "binding_revision" => 1}
    args = Released.args("home", @device, Map.merge(asked(type), bound))
    op = Coding.operation(type)
    many = for n <- 1..33, do: "h#{n}"

    for known <- [["codex"], ~w(codex claude paper), Enum.take(many, 32)],
        do: assert(Coding.validate(op, Map.put(args, "knows", known)) == :ok)

    for odd <- ["codex", %{}, [], [7], [""], [String.duplicate("h", 33)], many],
        do: assert({:error, _} = Coding.validate(op, Map.put(args, "knows", odd)))
  end

  describe "a home that runs the released engine" do
    test "reads the same offer as from a computer without the third, and lists the two", ctx do
      two = put_in(ctx.coding[:harnesses], [Harness.Codex, Harness.Claude])
      detail = fn ctx -> ctx |> payload() |> Released.offers() |> coding() end
      assert detail.(ctx) == detail.(two)

      assert %{agents: agents} = ctx |> payload() |> Released.offers() |> Released.target()
      assert agents == [{"codex", :login_found}, {"claude", :login_found}]
    end

    test "links to it, and is told of no third where it asks what the computer has", ctx do
      assert %{"agents" => agents, "continued" => true} = released!(ctx, "coding_continue")
      assert Enum.map(agents, & &1["vendor"]) == ~w(claude codex)
      assert %{"agents" => agents} = released!(ctx, "coding_refresh")
      assert Enum.map(agents, & &1["vendor"]) == ~w(claude codex)
    end

    # It reads none of it, so the computer asks it nothing before it sends the words. An app
    # that has never heard of them passes over the field, as over any other it does not know.
    test "hands on what a harness said as it refused to run, and loses nothing else", ctx do
      released!(ctx, "coding_continue")
      told = &released!(refusing(ctx, &1), "coding_check", %{"agent" => "codex"})
      assert %{"vendor" => "codex", "state" => "unverified"} = quiet = told.(nil)
      refute is_map_key(quiet, "vendor_message")
      assert told.("Update it.") == Map.put(quiet, "vendor_message", "Update it.")
    end

    # None of its apps draws it, and it says so by saying nothing.
    test "has no harness asked what is left of its plan, and waits for none", ctx do
      ctx = unanswered(ctx)
      %{"agents" => linked} = released!(ctx, "coding_continue")
      %{"agents" => looked} = released!(ctx, "coding_refresh")
      agent = released!(ctx, "coding_check", %{"agent" => "codex"})
      assert %{"ready" => true, "billing" => "subscription"} = agent
      for said <- [agent | linked ++ looked], do: refute(is_map_key(said, "usage"))
      unasked!(ctx)
    end

    # It has no word for either: it hands the turn on as it came, and passes over the plan.
    test "hands on which limit a turn there ran into, and loses nothing else", ctx do
      ctx = spent(ctx)
      released!(ctx, "coding_continue")
      sessions!(ctx, computer(ctx, "home"))
      %{"rows" => rows} = released!(ctx, "coding_list")
      %{"task_id" => id} = Enum.find(rows, &(&1["title"] == "claude"))
      failed!(ctx, id, "rate_limited", "You have used all of this week's plan.")
      watch = %{"after_seq" => 0, "recaps" => %{}}
      assert %{"index_rev" => rev} = released!(ctx, "coding_watch", watch)
      ask = &released!(ctx, &1, %{"task_id" => id})
      %{"turns" => [turn]} = ask.("coding_details")
      view = ask.("coding_open")
      for said <- [turn, view], do: refute(is_map_key(said, "limits_reached"))

      refused!(ctx, "home", id, "claude")
      more = released!(ctx, "coding_watch", Map.put(watch, "index_rev", rev))
      assert %{"events" => [], "signals" => signals} = more
      assert "usage" in Enum.map(signals, & &1["kind"])
      assert Released.heard(signals) == ["index"]
      assert ask.("coding_details")["turns"] == [Map.put(turn, "limits_reached", told())]
      assert ask.("coding_open") == Map.put(view, "limits_reached", told())
    end

    # It holds the page's first refused change, and every later one behind it, for good.
    test "takes in every change of the two, and is sent none that it would refuse", ctx do
      released!(ctx, "coding_continue")
      say(ctx, "home", changes())
      assert {:ok, {7, kept} = held} = drained(ctx, {0, []})
      assert kept == [{"result", "x1"}, {"result", "c1"}]

      say(ctx, "home", [result("p3", "paper"), result("x2", "codex")])
      assert {:ok, {9, kept}} = drained(ctx, held)
      assert kept == [{"result", "x1"}, {"result", "c1"}, {"result", "x2"}]
    end
  end

  # The choices of a new turn of Paper in a folder there.
  defp options!(ctx, there) do
    assert {:ok, folder} = Folders.folder(ctx.root, there, ctx.coding)
    draft = %{"folder_id" => folder.folder_id, "agent" => "paper"}
    assert {:ok, view} = Route.call(there, request(there, "options", draft))
    view
  end

  # The scope `s` bound to that computer, with a session of each harness on it that another
  # app has open at its prompt.
  defp listed!(ctx, s, target) do
    assert {:ok, there} = Route.select(s, target.executor_id)
    sessions!(ctx, there)
    there
  end

  # Those sessions, in a folder that the home of `there` may open.
  defp sessions!(ctx, there) do
    machine = &MachineStore.operation({:catalog, &1}, server: ctx.store)
    assert {:ok, sources} = machine.(:sources)
    assert {:ok, folder} = Folders.folder(ctx.root, there, ctx.coding)
    folder = %{folder | project_id: "project"}

    for %{vendor: vendor} = source <- sources, vendor != "codex" do
      assert {:ok, [_]} = machine.({:folders, source, [folder]})

      found =
        Map.merge(folder, %{native_id: vendor, title: vendor, agent: vendor})

      found = Map.merge(found, %{source: "desk", holder: "idle", updated_at: 1, archived: false})
      assert {:ok, 1} = machine.({:delta, source, [found]})
      held = {%{vendor => :quiet}, System.os_time(:second)}
      assert :ok = Shown.take(source, held, ctx.store, nil)
    end

    assert {:ok, _} = machine.({:grant, hd(sources), folder.folder_id, 1})
  end

  # The app that had those sessions open closed them.
  defp closed!(ctx) do
    assert {:ok, sources} = MachineStore.operation({:catalog, :sources}, server: ctx.store)
    none = {%{}, System.os_time(:second)}
    for source <- sources, do: assert(:ok = Shown.take(source, none, ctx.store, nil))
  end

  # By its harness, whether the app of `there` can have each session there shortened.
  defp offered_to(there) do
    assert {:ok, %{"rows" => rows}} = Route.call(there, request(there, "list"))

    for %{"agent" => agent, "allowed_actions" => actions, "task_id" => id} <- rows, into: %{} do
      assert "turn" in actions
      assert {:ok, view} = Route.call(there, request(there, "open", %{"task_id" => id}))
      assert view["allowed_actions"] == actions
      {agent, "compact" in actions}
    end
  end

  defp row(there, id) do
    assert {:ok, %{"rows" => rows}} = Route.call(there, request(there, "list"))
    Enum.find(rows, &(&1["task_id"] == id))
  end

  # Which of the four requests on session `id` there the app of `there` has an answer to.
  defp looked(there, id) do
    for op <- ~w(open details live cancel), answered?(there, op, id), do: op
  end

  defp answered?(there, op, id) do
    fields = %{"open" => %{}, "details" => %{}, "live" => %{"after_seq" => 0}}
    stop = %{"turn_id" => "turn-of-a-chat", "expected_rev" => 1}
    ask = fields |> Map.get(op, stop) |> Map.put("task_id", id)

    case Route.call(there, request(there, op, ask)) do
      {:ok, %{}} ->
        true

      {:error, reason} ->
        assert %{code: "access_required"} = Protocol.error("r", reason)
        false
    end
  end

  defp sent(there, vendor, more \\ %{}) do
    row = listed(there, vendor)
    Route.call(there, Map.merge(turn(there, row["task_id"], row["revision"]), more))
  end

  # The folders beside its own that the session of `vendor` there has, as its app is shown.
  defp folders_of(there, vendor) do
    task = %{"task_id" => listed(there, vendor)["task_id"]}
    assert {:ok, view} = Route.call(there, request(there, "open", task))
    view["extra_folders"]
  end

  defp listed(there, vendor) do
    assert {:ok, %{"rows" => rows}} = Route.call(there, request(there, "list"))
    assert %{} = row = Enum.find(rows, &(&1["title"] == vendor))
    row
  end

  defp turn(there, task, rev) do
    fields = %{"intent" => "continue", "task_id" => task, "expected_rev" => rev}
    request(there, "turn", Map.put(fields, "text", "Fold a crane"))
  end

  # What the computer's sessions did, in order: two of the harnesses are later than the two,
  # and one's sign-in was found missing and found again at one revision.
  defp changes do
    login = %{result("p1", "paper") | kind: "login", subject: "login.paper", outcome: nil}

    [
      result("x1", "codex"),
      %{result("p1", "paper") | kind: "request", subject: "decision", outcome: nil},
      login,
      %{login | kind: "login_cleared", agent: nil, at: nil},
      %{recap("d1") | agent: "pencil"},
      result("p2", "paper"),
      result("c1", "claude")
    ]
  end

  defp result(task, agent) do
    %{
      kind: "result",
      task_id: task,
      turn_id: "turn-" <> task,
      subject: "result",
      revision: 3,
      outcome: "completed",
      agent: agent,
      at: 1_750_000_000
    }
  end

  defp recap(task) do
    said = Jason.encode!(%{title: "A drawing", project_id: "studies", drops: 0})
    change = %{result(task, "codex") | kind: "recap", turn_id: nil, subject: "recap"}
    Map.put(change, :recap, said)
  end

  defp say(ctx, home, changes) do
    written(ctx, fn conn ->
      for change <- changes do
        change = Map.merge(change, %{home: home, owner: "main"})
        assert {:ok, _} = Journal.append(conn, change)
      end
    end)
  end

  # The newest turn of the session, as a CLI that stopped left it.
  defp failed!(ctx, task, failure, words) do
    written(ctx, fn conn ->
      sql = """
      INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,status,outcome,failure,
        vendor_message,started_at,ended_at)
      SELECT 'turn-stopped',task_id,1,thread_id,'a','continue','failed','failed',?2,?3,1,2
      FROM coding_threads WHERE task_id=?1
      """

      {:ok, stmt} = Exqlite.Sqlite3.prepare(conn, sql)
      :ok = Exqlite.Sqlite3.bind(stmt, [task, failure, words])
      :done = Exqlite.Sqlite3.step(conn, stmt)
      :ok = Exqlite.Sqlite3.release(conn, stmt)
      assert {:ok, 1} = Exqlite.Sqlite3.changes(conn)
    end)
  end

  # The session of `vendor` there, as one that a chat started, whose turn is over and whose
  # folder its owner took back. No chat can have a linked computer start one.
  defp of_a_chat!(ctx, there, vendor) do
    %{"task_id" => id} = listed(there, vendor)

    written(ctx, fn conn ->
      for sql <- [
            """
            INSERT INTO coding_turns(turn_id,task_id,seq,thread_id,actor,intent,status,outcome,
              started_at,ended_at)
            SELECT 'turn-of-a-chat',task_id,1,thread_id,'a','start','completed','completed',1,2
            FROM coding_threads WHERE task_id='#{id}'
            """,
            """
            INSERT INTO coding_runs(run_id,vendor,status,worktree_root,lock_roots_json,lineage,
              created_at,task_id,thread_id,turn_id)
            SELECT 'hr_crane','#{vendor}','completed','/h','["/h"]','chat:main-1','1',task_id,
              thread_id,'turn-of-a-chat' FROM coding_threads WHERE task_id='#{id}'
            """,
            "UPDATE coding_threads SET source='one_shot' WHERE task_id='#{id}'"
          ] do
        :ok = Exqlite.Sqlite3.execute(conn, sql)
        assert {:ok, 1} = Exqlite.Sqlite3.changes(conn)
      end
    end)

    machine = &MachineStore.operation({:catalog, &1}, server: ctx.store)
    assert {:ok, [source | _]} = machine.(:sources)
    assert {:ok, folder} = Folders.folder(ctx.root, there, ctx.coding)
    assert {:ok, %{revision: rev}} = machine.({:folder, source, folder.folder_id})
    assert {:ok, {:revoked, _}} = machine.({:ungrant, source, folder.folder_id, rev})
    id
  end

  # Once the computer's own harness has said which limit refused that turn of `home`.
  defp refused!(ctx, home, task, vendor) do
    turn = %{task_id: task, turn_id: "turn-stopped", agent: vendor, account: "account"}
    assert :ok = LimitsReached.find(computer(ctx, home), Map.put(turn, :model, nil))

    for pid <- Task.Supervisor.children(ctx.coding[:task_supervisor]) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, _, _}, 10_000
    end
  end

  defp told,
    do: [%{"length" => "Week", "used" => 100, "mark" => "used_up", "opens_at" => 1_804_150_800}]

  defp written(%{store: store}, write) do
    %{path: path} = :sys.get_state(store)
    {:ok, conn} = Exqlite.Sqlite3.open(path, mode: :readwrite)

    try do
      write.(conn)
    after
      :ok = Exqlite.Sqlite3.close(conn)
    end
  end

  # --- the computer -------------------------------------------------------------

  defp linked(root) do
    relay = %{"url" => "https://relay.example.invalid", "quic_port" => 7842}

    primary = %{
      name: "north-box",
      gateway_pk: <<7::256>>,
      node_id: String.duplicate("a", 64),
      relays: [relay],
      relays_rev: String.duplicate("b", 16)
    }

    DesktopLink.write(root, %{device_id: @device, key: :file, primary: primary, epoch: 5})
  end

  defp switches, do: [enabled: true, reviewed: true, coding: true]

  # What it sends of its offers.
  defp payload(ctx) do
    facts =
      Facts.read(
        os: :macos,
        arch: "arm64",
        landlock: :not_asked,
        helpers: %{},
        roots: [],
        home: "/h"
      )

    facts = Map.merge(facts, Link.facts(ctx.root, switches(), ctx.coding))
    offers = Offers.compute([Offers.module(:coding)], switches(), facts)
    assert {:ok, payload, _rev} = Offers.encode(offers)
    payload
  end

  defp coding(offers), do: Enum.find(offers, &(&1["id"] == "coding"))

  # The computer itself, as the owner of that home's sessions on it.
  defp computer(ctx, home) do
    %{executor_id: id} = ctx |> payload() |> Released.offers() |> Released.target()
    %{home: home, owner: "main", executor_id: id, store: ctx.store, opts: ctx.coding}
  end

  # What its offer says of the harnesses beside the first two.
  defp offered(ctx),
    do: (ctx |> payload() |> Jason.decode!() |> Map.fetch!("offers") |> coding())["agents"]

  # A request of its home, as the link brings it, and the answer as it takes it back.
  defp ran(ctx, op, args) do
    context = %{origin: :code, turn: nil, home: ctx.root, epoch: 5, coding: ctx.coding}
    context = Map.put(context, :live_switches, &switches/0)

    case Coding.run(op, json(args), nil, context) do
      {:ok, view, nil} -> json(view)
      {:refused, _, sentence} -> flunk(sentence)
    end
  end

  defp json(value), do: value |> Jason.encode!() |> Jason.decode!()

  # --- the home -----------------------------------------------------------------

  defp home!(ctx) do
    path = Path.join(ctx.root, "home.db")
    store = CodingStore.start!()
    child = {Repo, name: nil, enabled: true, coding_store: store, database_path: path}
    %{home: start_supervised!(child), home_store: store}
  end

  # One that is `older` runs engine 0.23.0.
  defp opened(ctx, more) do
    sent = if ctx[:older], do: Released.offer(payload(ctx)), else: payload(ctx)
    assert {:ok, offers} = Offers.decode(sent)
    studio = %{device_id: @device, name: "Studio", connected: true, offers: offers}
    test = self()

    invoke = fn %{device_id: device}, Coding, op, args, _actor, _opts ->
      if ctx[:older], do: assert(Released.takes?(args))
      send(test, {:asked, args})
      answer = ran(ctx, op, args)
      send(test, {:answered, answer})
      {:ok, %Outcome{status: :ok, computer: device, result: answer}}
    end

    opts = [
      repo: ctx.home,
      registry: ctx.clients,
      enabled?: fn -> true end,
      passive: ctx.coding[:passive],
      computers: fn -> {:ok, [studio]} end,
      invoke: invoke,
      computer_name: "Garden VM",
      always_on?: false,
      epoch: 5
    ]

    assert {:ok, s, hello} = Service.open(@phone, Keyword.merge(opts, more))
    {s, hello}
  end

  defp continue!(s, hello) do
    target = hello.targets |> List.last() |> target()
    ask = request(s, "continue", Map.put(target, "expected_rev", 0))
    assert {:ok, view} = Service.call(s, ask)
    view
  end

  # A computer whose Codex ends with an error when it is asked anything, having said `words`.
  defp refusing(ctx, words) do
    check = fn
      "codex", _ -> Map.merge(%{vendor: "codex", state: :unverified, ready: false}, said(words))
      vendor, opts -> ctx.coding[:check].(vendor, opts)
    end

    put_in(ctx.coding[:check], check)
  end

  defp said(nil), do: %{}
  defp said(words), do: %{vendor_message: words}

  # A computer whose harnesses are signed in with a plan, `share` of its week used.
  defp planned(ctx, share, model \\ nil),
    do: update_in(ctx.coding, &Keyword.merge(&1, plan(share, model)))

  defp plan(share, model) do
    check = signed_in(%{billing: :subscription})
    [check: check] ++ CodingDriver.usage(fn _vendor, _opts -> {:ok, [week(share, model)]} end)
  end

  # A computer whose harnesses are signed in with a plan that has nothing left this week.
  defp spent(ctx) do
    used_up = %{week(100, nil) | opens_at: 1_804_150_800, mark: :used_up}
    usage = CodingDriver.usage(fn _vendor, _opts -> {:ok, [used_up]} end)
    update_in(planned(ctx, 100).coding, &Keyword.merge(&1, usage))
  end

  defp week(share, model),
    do: %{minutes: 10_080, model: model, used: share, opens_at: nil, mark: :ok}

  # A computer whose harnesses have a plan, tell the test when they are asked of it, and never
  # answer that.
  defp unanswered(ctx) do
    test = self()

    usage =
      CodingDriver.usage(fn vendor, _opts ->
        send(test, {:asked_of_its_plan, vendor})
        Process.sleep(:infinity)
      end)

    check = signed_in(%{billing: :subscription})
    update_in(ctx.coding, &Keyword.merge(&1, [check: check] ++ usage))
  end

  # A question starts in a process of its own, after its owner has noted it.
  defp unasked!(ctx) do
    assert %{questions: none, held: none} = :sys.get_state(ctx.coding[:usage_check])
    assert none == %{}
    refute_received {:asked_of_its_plan, _}
  end

  # A computer whose harnesses have one model to choose.
  defp choices(ctx, more \\ %{}) do
    row = %{model: "crane", label: "Crane", efforts: [], default: true, overflow: false}
    row = Map.merge(row, more)
    host = %{version: "3.1.4", binary: "/bin/cat", config: %{}, default_model: nil, models: [row]}
    put_in(ctx.coding[:inspect_agent], fn _task, _opts -> {:ok, host} end)
  end

  # A computer whose Claude Code lists one skill.
  defp commanded(ctx) do
    skill = %{
      name: "crane",
      description: "Fold a crane.",
      kind: "skill",
      sign: "/",
      source: "user"
    }

    host = %{version: "3.1.4", binary: "/bin/cat", config: %{}, default_model: nil, models: []}
    host = Map.put(host, :commands, Commands.kept("claude", [skill]))
    put_in(ctx.coding[:inspect_agent], fn _task, _opts -> {:ok, host} end)
  end

  defp commands(ctx, there, agent) do
    assert {:ok, folder} = Folders.folder(ctx.root, there, ctx.coding)
    draft = %{"folder_id" => folder.folder_id, "agent" => agent}
    Route.call(there, request(there, "commands", draft))
  end

  # What every request so far said to that computer.
  defp sent_args(sent \\ []) do
    receive do
      {:asked, args} -> sent_args([args | sent])
    after
      0 -> sent
    end
  end

  defp signed_in(more) do
    found = %{state: :ready, ready: true, account_id: "account"}
    fn vendor, _opts -> found |> Map.merge(more) |> Map.put(:vendor, vendor) end
  end

  # What the home's own computer, whose plan is another account's, runs with.
  defp at_home(ctx, share) do
    checks = Supervisor.child_spec({AccountCheck, name: nil}, id: :checks_here)

    [
      index: index!(ctx.home_store),
      task_supervisor: ctx.coding[:task_supervisor],
      account_check: start_supervised!(checks),
      harnesses: [Harness.Codex, Harness.Claude, PaperHarness],
      vendor_opts: [find_executable: fn _ -> nil end],
      total_memory_bytes: 8_589_934_592
    ] ++ plan(share, nil)
  end

  # By its harness's name, the share used of each plan that `view` tells of.
  defp used(%{"agents" => agents}) do
    for %{"vendor" => vendor, "usage" => %{"limits" => [%{"used" => share}]}} <- agents,
        into: %{},
        do: {vendor, share}
  end

  defp target(target), do: target |> Map.take([:executor_id, :binding_revision]) |> json()

  # What the released home asks for, and the page it is given.
  defp released!(ctx, type, fields \\ %{}) do
    %{executor_id: id, binding_revision: rev} =
      ctx |> payload() |> Released.offers() |> Released.target()

    bound = %{"type" => type, "executor_id" => id, "binding_revision" => rev}
    req = if type == "coding_watch", do: bound, else: Map.merge(bound, asked(type))
    op = Coding.operation(type)
    answer = ran(ctx, op, Released.args("home", @device, Map.merge(req, fields)))
    assert {:ok, view} = Released.answer(answer)
    view
  end

  defp asked(type) do
    ask = %{"coding_v" => 2, "request_id" => "r_" <> type}

    if type == "coding_continue",
      do: Map.merge(ask, %{"action_window" => "w1", "expected_rev" => 0}),
      else: ask
  end

  # Watches and acknowledges until the computer has nothing more, as its `Home.Sync` does.
  defp drained(ctx, {last, _kept} = held) do
    watch = %{"after_seq" => last, "recaps" => %{}}
    %{"events" => events, "more" => more} = released!(ctx, "coding_watch", watch)

    with {:ok, held} <- Released.commit(held, "home", events) do
      %{"seq" => seq, "event_id" => id} = List.last(events)
      ack = %{"through" => seq, "event_id" => id}
      assert %{"through" => ^seq} = released!(ctx, "coding_watch", ack)
      if more, do: drained(ctx, held), else: {:ok, held}
    end
  end
end
