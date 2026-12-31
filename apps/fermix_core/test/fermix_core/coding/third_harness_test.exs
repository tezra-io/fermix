defmodule FermixCore.Coding.ThirdHarnessTest do
  @moduledoc """
  Code with a harness on the list that nothing else in the tree names
  (`FermixTestSupport.PaperHarness`). Each place that once held the two names says
  what the harness answers here, and still refuses a name on no list. Its sessions
  cannot be read or run yet, so what is here is what a name alone decides.
  """
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor
  alias FermixCore.Coding.Executor.AccountCheck
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Executor.Sync
  alias FermixCore.Coding.Executor.TerminalCards
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Home
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.ModelLabels
  alias FermixCore.Coding.Telemetry
  alias FermixCore.Computers.Outcome
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.SignIn
  alias FermixCore.Management.Router
  alias FermixCore.Sandbox.Config
  alias FermixCore.Sandbox.PathPolicy
  alias FermixTestSupport.CodeNotices
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.PaperHarness
  alias FermixTestSupport.SafeRm

  defmodule Unsure do
    @moduledoc "Holds a terminal's requests, and cannot tell whether an answer arrived."
    use GenServer

    def start_link(_opts), do: GenServer.start_link(__MODULE__, nil)

    @impl true
    def init(nil), do: {:ok, nil}

    @impl true
    def handle_call({:answer, _place, _actor, _request}, _from, nil),
      do: {:reply, {:error, :outcome_unknown}, nil}
  end

  # A computer that has the third one beside the two Fermix ships.
  @here [Harness.Codex, Harness.Claude, PaperHarness]

  describe "what a computer offers" do
    test "its offer tells the third after the two" do
      scope = %{
        executor_id: "lab",
        binding_revision: 1,
        opts: [
          harnesses: @here,
          total_memory_bytes: 8_000_000_000,
          passive: fn v, _ -> %{vendor: v, state: :missing, ready: false, recovery: nil} end
        ]
      }

      assert offered(scope) == ["codex", "claude", "paper"]
      assert offered(%{scope | opts: Keyword.delete(scope.opts, :harnesses)}) == ~w(codex claude)
    end

    # Code cannot find its profile yet, so its own check ends without an answer.
    @tag :capture_log
    test "a refresh tells it too, all three in the order of their names" do
      store = CodingStore.start!()
      index = start_supervised!({Index, name: nil, store: store, enabled?: fn -> false end})
      tasks = start_supervised!(Task.Supervisor)
      checks = start_supervised!({AccountCheck, name: nil})
      home = SafeRm.make_tmp_dir!("third-harness-refresh")
      on_exit(fn -> SafeRm.rm_rf!(home) end)

      scope = %{
        home: "home",
        owner: "owner",
        executor_id: "lab",
        store: store,
        authorized?: fn -> true end,
        opts: [
          harnesses: @here,
          index: index,
          task_supervisor: tasks,
          vendor_opts: [home: home, codex_home: home, claude_config_dir: home],
          account_check: checks,
          total_memory_bytes: 8_000_000_000,
          check: fn v, _ -> %{vendor: v, state: :missing, ready: false, recovery: nil} end
        ]
      }

      assert {:ok, %{agents: agents}} = Executor.call(scope, %{"type" => "coding_refresh"})
      assert Enum.map(agents, & &1.vendor) == ["claude", "codex", "paper"]
    end

    test "Check again takes its name, and names it when none is named" do
      test = self()
      absent = &%{vendor: &1, available?: false, version: nil, auth: :absent}
      found = Map.new(~w(codex claude), &{&1, absent.(&1)})

      probes = [
        harness_vendors: fn -> send(test, :probed) && found end,
        machine: fn -> "this computer" end,
        engine_role: fn -> :primary end
      ]

      dir = SafeRm.make_tmp_dir!("third-harness-check")
      on_exit(fn -> SafeRm.rm_rf!(dir) end)
      opts = [probes: probes, sign_in: [path: MachineStore.path(dir)], harnesses: @here]

      assert {:ok, _} = check_again(%{"vendors" => ["paper"]}, opts)
      assert_received :probed
      assert {:ok, _} = check_again(%{}, opts)
      assert_received :probed
      assert {:error, :invalid_params, _} = check_again(%{"vendors" => ["cursor"]}, opts)
      # A computer that does not offer it has no such name.
      assert {:error, :invalid_params, _} =
               check_again(%{"vendors" => ["paper"]}, Keyword.delete(opts, :harnesses))

      refute_received :probed
    end
  end

  describe "a request or a message with its name" do
    test "is one Code knows" do
      check = %{"type" => "coding_check", "coding_v" => 2, "executor_id" => "lab"}
      check = Map.merge(check, %{"binding_revision" => 1, "request_id" => "r1"})
      assert Protocol.validate(Map.put(check, "agent", "paper")) == :ok

      for unknown <- ["cursor", "Paper", nil],
          do: assert({:error, _} = Protocol.validate(Map.put(check, "agent", unknown)))
    end

    test "a change of its sign-in is known by its subject" do
      assert Protocol.login_subject?("login.paper")
      assert Protocol.login_subject?("login.codex")

      for other <- ["login.cursor", "login.", "paper", nil],
          do: refute(Protocol.login_subject?(other))
    end

    test "a turn of its is told as its own" do
      assert %{vendor: "paper", rail: "code"} =
               Telemetry.metadata(%{turn_id: "t1", agent: "paper"})

      assert_raise ArgumentError, fn -> Telemetry.metadata(%{turn_id: "t1", agent: "cursor"}) end
    end

    test "the home's watch over its sign-in alert is answered" do
      store = CodingStore.start!()

      watch = %{
        "type" => "coding_watch",
        "executor_id" => "lab",
        "binding_revision" => 1,
        "check" => "login",
        "subject" => "login.paper",
        "task_id" => "task",
        "turn_id" => "turn"
      }

      assert Sync.valid?(watch)
      refute Sync.valid?(%{watch | "subject" => "login.cursor"})
      s = %{home: "home", owner: "owner", store: store}
      assert Sync.watch(s, watch) == {:ok, %{"active" => false}}
    end
  end

  describe "a linked computer's changes" do
    setup do
      ctx = CodeNotices.start!()
      registry = :"third_harness_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :duplicate, name: registry})
      {:ok, _} = Registry.register(registry, {:index, "home", "main"}, :desktop)
      Map.put(ctx, :registry, registry)
    end

    test "with its name are taken, and with an unknown one are not", ctx do
      event = &CodeNotices.event(%{home: "home", owner: "main"}, 1, agent: &1)
      assert {:error, :invalid_change} = followed(ctx, events: [event.("cursor")])
      assert {:ok, 1, 1, false} = followed(ctx, events: [event.("paper")])
    end

    test "that its choices are new reaches the owner's apps", ctx do
      options = &%{"kind" => "options", "agent" => &1, "folder" => "orchard"}
      assert {:ok, _, _, _} = followed(ctx, signals: Enum.map(~w(cursor paper), options))
      assert_received {:coding_options, "lab", "paper", "orchard"}
      refute_received {:coding_options, "lab", "cursor", "orchard"}
    end

    test "to its sign-in are kept as a notice until it signs in", ctx do
      s = %{home: "home", owner: "main", executor_id: "lab", repo: ctx.repo}
      login = [task: "task", turn: "turn", subject: "login.paper", agent: "paper"]
      :ok = CodeNotices.publish(s, 1, [kind: "login"] ++ login)
      :ok = CodeNotices.publish(s, 2, [kind: "login_cleared"] ++ login)
      unknown = CodeNotices.event(s, 3, kind: "login", subject: "login.cursor", agent: "cursor")
      assert CodeNotices.home(s, {:change, "lab", unknown, nil}) == {:error, :invalid_change}
    end
  end

  describe "this computer's store" do
    setup do
      store = CodingStore.start!()
      source = %{home: "home", owner: "owner", vendor: "paper", account_id: "a", generation: "p"}
      {:ok, :active} = MachineStore.operation({:catalog, {:activate, source}}, server: store)
      %{store: store, source: source}
    end

    test "a session with no title of its own goes by the harness's", ctx do
      row = %{
        native_id: "sheet-1",
        cwd: "/orchard",
        root: "/orchard",
        agent: "paper",
        source: "cli",
        holder: "unknown",
        updated_at: 10,
        project_id: "project",
        folder_id: "folder",
        archived: false
      }

      assert {:ok, 1} = catalog(ctx, {:page, ctx.source, [row], nil, :complete})
      assert {:ok, %{rows: [shown]}} = catalog(ctx, {:list, ctx.source, %{}})
      assert {shown.agent, shown.title} == {"paper", "Paper Harness session"}
    end

    test "its profile, its choices and its models' names are kept", ctx do
      assert catalog(ctx, {:profile, ctx.source, "paper"}) == {:ok, "p"}
      assert catalog(ctx, {:preference, ctx.source, "paper"}) == {:ok, {%{}, 0}}
      choice = {:save_preference, ctx.source, "paper", 0, %{"mode" => "plan"}}
      assert catalog(ctx, choice) == {:ok, %{revision: 1}}
      assert catalog(ctx, {:preference, ctx.source, "paper"}) == {:ok, {%{"mode" => "plan"}, 1}}
      assert catalog(ctx, {:model_labels, "paper", %{"a5" => "A5"}}) == {:ok, 0}
    end

    test "an unknown name is refused where it was", ctx do
      for op <- [
            {:profile, ctx.source, "cursor"},
            {:preference, ctx.source, "cursor"},
            {:save_preference, ctx.source, "cursor", 0, %{}}
          ],
          do: assert(catalog(ctx, op) == {:error, :invalid_catalog_operation})

      assert recaps(ctx, {:unable, "cursor", "/bin/cursor"}) == {:error, :invalid_recap}
      assert_raise ArgumentError, fn -> ModelLabels.save(nil, "cursor", %{}, 1) end
    end

    test "a turn that found it signed out raises its own sign-in alert" do
      store = CodingStore.start!()
      root = SafeRm.make_tmp_dir!("third-harness-turn")
      on_exit(fn -> SafeRm.rm_rf!(root) end)
      turn = CodingStore.begin_turn!(store, "home", root, "paper")
      turn = Map.put(turn, :failure, "authentication_required")
      settled = {:turn, {:settle, turn, "failed", :release}}
      assert {:ok, %{outcome: "failed"}} = MachineStore.operation(settled, server: store)
      pending = {:journal, {:pending, "home"}}
      assert {:ok, changes} = MachineStore.operation(pending, server: store)
      assert {"login", "login.paper"} in Enum.map(changes, &{&1.kind, &1.subject})
    end

    test "that it cannot give recaps is noted", ctx do
      assert recaps(ctx, {:unable, "paper", "/bin/paper"}) == {:ok, :noted}
      assert recaps(ctx, :unable) == {:ok, [{"paper", "/bin/paper"}]}
    end
  end

  describe "what is said of it" do
    test "goes by its shown name" do
      assert SignIn.marked_sentence("paper", "this Mac") =~
               "Paper Harness failed to sign in on its last run on this Mac. Sign in again " <>
                 "(run paper login in a terminal)"

      signed_out = %{vendor: "paper", reason: "signed_out"}
      assert SignIn.run_note(signed_out, machine: "this Mac") =~ "Sign in to Paper Harness"
      assert SignIn.run_note(%{signed_out | vendor: "cursor"}, machine: "this Mac") == ""
    end

    test "a terminal's answer that nothing confirms names it" do
      holder = start_supervised!(Unsure)
      scope = %{home: "home", owner: "owner", actor: "phone", opts: [terminal_requests: holder]}
      answer = %{"type" => "coding_answer", "task_id" => "task", "turn_id" => "turn"}
      answer = Map.merge(answer, %{"decision_id" => "decision", "request_id" => "r1"})

      assert TerminalCards.control(scope, %{agent: "paper"}, answer) ==
               {:error,
                {:outcome_unknown,
                 "Paper Harness has not confirmed your answer yet. Look in the terminal."}}
    end

    test "the agent's list of sessions names it, and says nothing for one that is gone" do
      now = ~U[2026-03-14 09:26:53Z]
      at = DateTime.to_unix(now) - 60

      rows =
        for agent <- ~w(paper cursor),
            do: %{task_id: agent, title: "Plums", agent: agent, label: "orchard", turn_at: at}

      said = Home.Brief.several("ab", %{sessions: rows, more: false}, now)
      assert said =~ ~s(- paper: "Plums", Paper Harness, project "orchard")
      assert said =~ ~s(- cursor: "Plums", , project "orchard")
    end
  end

  describe "its CLI and its sign-in" do
    test "the engine's own watchers take its name" do
      index = start_supervised!({Index, name: nil, store: nil, enabled?: fn -> false end})
      assert Index.watched("paper", index) == []
      assert Index.not_ready({"home", "owner", "paper"}, :missing, index) == :ok
      assert_raise ArgumentError, fn -> Index.watched("cursor", index) end

      checks = start_supervised!({AccountCheck, name: nil})
      assert AccountCheck.forget({"home", "owner", "paper"}, account_check: checks) == :ok
    end

    test "its program starts as any other's" do
      opts = [home: "/home/someone", path: "/usr/bin", user: "someone"]
      assert {:ok, %{env: env}} = Native.plan("paper", "/bin/cat", [], opts)
      assert env["HOME"] == "/home/someone"
      assert_raise ArgumentError, fn -> Native.plan("cursor", "/bin/cat", [], opts) end
    end

    test "no task reads where it keeps its sign-in" do
      home = SafeRm.make_tmp_dir!("third-harness-stores")
      on_exit(fn -> SafeRm.rm_rf!(home) end)
      fermix = Path.join(home, ".fermix")
      config = Config.normalize(mode: :open, os_home: home, home: fermix)

      for held <- [".paper", ".paper/token", ".codex/auth.json", ".claude/.credentials.json"] do
        path = home |> Path.join(held) |> PathPolicy.canonical_path()
        assert {:error, {:protected_path, ^path}} = PathPolicy.allowed_path?(path, config)
      end

      assert :ok = PathPolicy.allowed_path?(Path.join(home, "papers"), config)
    end
  end

  defp offered(scope), do: Enum.map(Home.Service.offer(scope, "Lab").agents, & &1.vendor)

  defp check_again(params, opts) do
    request = %{
      request_id: "r-1",
      protocol_version: 2,
      method: "coding_agents.check",
      params: params
    }

    Router.route(request, operation_opts: opts)
  end

  defp catalog(ctx, op), do: MachineStore.operation({:catalog, op}, server: ctx.store)
  defp recaps(ctx, op), do: MachineStore.operation({:recaps, op}, server: ctx.store)

  # What the home does with one answer of a linked computer to its watch.
  defp followed(ctx, answer) do
    events = answer |> Keyword.get(:events, []) |> Jason.encode!() |> Jason.decode!()
    signals = Keyword.get(answer, :signals, [])
    reply = %{"events" => events, "signals" => signals, "index_rev" => 1, "more" => false}
    # The same words answer the acknowledgement.
    result = %{"result" => Map.put(reply, "through", 1)}
    done = %Outcome{status: :ok, computer: "computer", result: result}

    Home.Sync.follow(
      %{
        peer: %{device_id: "computer", connected: true},
        home: "home",
        owner: "main",
        actor: "owner",
        stream: "follow",
        device: "phone",
        client: :phone,
        epoch: 1,
        binding_revision: 1,
        executor_id: "lab",
        repo: ctx.repo,
        authorized?: fn -> true end,
        opts: [invoke: fn _, _, _, _, _, _ -> {:ok, done} end, registry: ctx.registry]
      },
      nil
    )
  end
end
