defmodule FermixCore.Coding.ThirdHarnessHoldsTest do
  @moduledoc """
  Who has the sessions of a harness open that nothing else in the tree names.
  `FermixTestSupport.PencilHarness` can be asked, so an open session of it, a turn and a
  recap ask it, and take its answer as they take Claude Code's and Codex's.
  `FermixTestSupport.PaperHarness` has sessions that nobody but Fermix opens, so nothing
  runs or is asked for it. `FermixTestSupport.ChalkHarness` cannot always tell, so a session
  of it that Fermix did not start takes no message.
  """
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.CodexWatch
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.Recap
  alias FermixCore.Coding.Executor.Shown
  alias FermixCore.Coding.Executor.Supervisor, as: CodingSupervisor
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Pages
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.ChalkHarness
  alias FermixTestSupport.CodeProjects
  alias FermixTestSupport.PaperHarness
  alias FermixTestSupport.PencilHarness
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]

  # What the harness answers of its sessions now, told to the test as it is asked.
  setup do
    held = start_supervised!({Agent, fn -> %{} end}, id: :held)
    test = self()

    holds = fn ->
      send(test, {:asked, self()})
      {:ok, %{held: Agent.get(held, & &1), processes: []}}
    end

    %{held: held, vendor_opts: [pencil_holds: holds, chalk_holds: holds]}
  end

  defp has(ctx, held), do: Agent.update(ctx.held, fn _ -> held end)

  describe "an app that has a session of it open" do
    setup :listed

    test "is told who else has, at once and while it stays open", ctx do
      # One that no other test's sessions reach, as they would one of that name.
      shown = asks(ctx, name: nil)
      ctx = put_in(ctx.s.opts[:shown], shown)
      assert row(ctx, "one") == %{"holder" => "idle", "restriction" => nil}
      has(ctx, %{"one" => :quiet})
      id = opened(ctx, "one")
      answered(shown)
      assert row(ctx, "one") == %{"holder" => "external", "restriction" => "held_elsewhere"}

      for {held, holder, word} <- [
            {%{"one" => :working}, "external", "external_writer"},
            {%{"one" => :unsaid}, "external", "external_writer"},
            {%{}, "idle", nil}
          ] do
        has(ctx, held)
        send(shown, {:tick, elem(:sys.get_state(shown).tick, 0)})
        answered(shown)
        assert row(ctx, "one") == %{"holder" => holder, "restriction" => word}
      end

      assert {:ok, _} = Service.call(ctx.s, request(ctx.s, "close", %{"task_id" => id}))
      assert :sys.get_state(shown).leases == %{}
    end

    test "asks nobody of a harness whose sessions nobody else opens", ctx do
      s = %{ctx.s | opts: Keyword.put(ctx.s.opts, :shown, self())}
      opened(%{ctx | s: s}, "crane")
      refute_received {:"$gen_cast", _lease}
      opened(%{ctx | s: s}, "one")
      assert_received {:"$gen_cast", {:lease, {_scope, _actor, _id}, :read}}
    end
  end

  describe "a turn" do
    setup :listed

    test "is refused while another app has the session, which is asked once first", ctx do
      hold(ctx, "one", :quiet)

      for {held, word} <- [{:quiet, :held_elsewhere}, {:working, :external_writer}] do
        has(ctx, %{"one" => held})
        assert sent(ctx, "one") == {:error, word}
        assert_received {:asked, asker} when asker == self()
        refute_received {:asked, _}
        refute_received {:prepared, _}
      end
    end

    test "goes in once that app let the session go", ctx do
      hold(ctx, "one", :quiet)
      assert sent(ctx, "one") == {:error, :stale_options}
      assert_received {:asked, _}
      assert_received {:prepared, "pencil"}
      assert %{"holder" => "idle"} = row(ctx, "one")
    end

    # Nothing newer is to be had then, whether a process of its own follows it or none does.
    test "is refused by what is known where the harness cannot be asked", ctx do
      hold(ctx, "crane", :quiet)
      # Its sentence is its own: no copy of this session can be made to go on in.
      assert {:error, {:held_elsewhere, said}} = sent(ctx, "crane")
      refute said =~ ~r/fork/i
      refute_received {:asked, _}
    end
  end

  # Nothing says of such a session whether a terminal still has it: its own list does not,
  # and nobody can be asked who always knows.
  describe "a session that nothing can say is closed elsewhere" do
    setup :listed

    @sentence "This session was started outside Fermix and may still be open in Chalk Harness. " <>
                "Fork it to continue here."

    test "takes no turn, and a copy of it does", ctx do
      row = row!(ctx, "slate")

      assert Map.take(row, ~w(activity holder restriction allowed_actions)) == %{
               "activity" => "idle",
               "holder" => "idle",
               "restriction" => "hold_unknown",
               "allowed_actions" => ~w(open history fork update forget)
             }

      assert {:error, {:hold_unknown, @sentence} = why} = sent(ctx, "slate")
      assert %{code: "hold_unknown", message: @sentence} = Protocol.error("r", why)
      # Whatever a new look said, it would not be that the session is free.
      refute_received {:asked, _}
      refute_received {:prepared, _}

      assert sent(ctx, "slate", "fork") == {:error, :stale_options}
      assert_received {:prepared, "chalk"}
    end

    test "says who has it while that is known, and no longer once it is over", ctx do
      for {held, word} <- [{:quiet, "held_elsewhere"}, {:working, "external_writer"}] do
        has(ctx, %{"slate" => held})
        assert asked_anew(ctx) == :ok
        assert row(ctx, "slate") == %{"holder" => "external", "restriction" => word}
        assert sent(ctx, "slate") == {:error, String.to_existing_atom(word)}
      end

      has(ctx, %{})
      assert asked_anew(ctx) == :ok
      assert row(ctx, "slate") == %{"holder" => "idle", "restriction" => "hold_unknown"}
      assert {:error, {:hold_unknown, _}} = sent(ctx, "slate")
    end

    # Those Fermix keeps nowhere else, so who has one open is known.
    test "is not one Fermix started, nor one of a harness that says who has it" do
      for source <- ["code", "one_shot"] do
        task = %{agent: "chalk", source: source, holder: "idle", quiet: false}
        assert {source, Pages.hold(task)} == {source, nil}
      end

      for agent <- ["codex", "claude", "pencil", "paper"] do
        task = %{agent: agent, source: "listed", holder: "idle", quiet: false}
        assert {agent, Pages.hold(task)} == {agent, nil}
      end
    end

    test "is pinned, and leaves the list, as the owner says", ctx do
      %{"task_id" => id, "revision" => rev} = row!(ctx, "slate")
      pin = %{"task_id" => id, "expected_rev" => rev, "pinned" => true}
      assert {:ok, %{"revision" => rev}} = Service.call(ctx.s, request(ctx.s, "update", pin))
      assert %{"restriction" => "hold_unknown", "pinned" => true} = row!(ctx, "slate")
      gone = %{"task_id" => id, "expected_rev" => rev}
      assert {:ok, _} = Service.call(ctx.s, request(ctx.s, "forget", gone))
      assert {:ok, %{"rows" => rows}} = Service.call(ctx.s, request(ctx.s, "list"))
      refute "slate" in Enum.map(rows, & &1["title"])
    end
  end

  # What Fermix keeps loaded falls behind once a process of another app goes on with it.
  test "a session Fermix keeps loaded is unloaded for its own harness's answer alone", ctx do
    registry = registry()

    for agent <- ["claude", "pencil"], id <- ["one", "two"] do
      kept = {{"home", "main", agent}, {id, 41}}
      {:ok, _} = Registry.register(registry, :retained, kept)
    end

    for {pid, unloaded} <- [{41, 0}, {99, 1}] do
      holds = fn -> {:ok, %{held: %{"one" => :quiet}, processes: [{"one", pid}]}} end
      opts = [registry: registry, vendor_opts: [pencil_holds: holds]]
      assert Shown.fresh("pencil", [], opts) == :ok
      assert length(released()) == unloaded, inspect(pid)
    end

    assert Shown.fresh("codex", [], registry: registry, vendor_opts: ctx.vendor_opts) == :unasked
  end

  # The second it cannot tell of, and its record has a turn that runs: nothing says that
  # it was cut off.
  test "a recap waits while another app is at work in the session, or may be", ctx do
    ctx = Map.merge(ctx, listed(ctx))

    job = %{
      agent: "pencil",
      native_id: "one",
      model: nil,
      last: nil,
      outcome: nil,
      quiet_s: 300,
      cwd: ctx.dir,
      root: ctx.dir
    }

    program = [find_executable: fn "pencil" -> "/bin/true" end, pencil_turn: "turn-1"]

    for {word, restriction} <- [{:unsaid, nil}, {:working, "external_writer"}] do
      has(ctx, %{"one" => word})
      assert Recap.ask(ctx.s, job, program ++ ctx.vendor_opts) == :later
      assert_received {:asked, _}
      assert %{"restriction" => ^restriction} = row(ctx, "one")
    end
  end

  describe "the processes that learn who has a session open" do
    test "are those the harnesses of this computer need, and none for one that needs none" do
      ids = fn children -> Enum.map(children, &Supervisor.child_spec(&1, []).id) end
      shipped = [Index, CodexWatch, {Shown, "claude"}, {Shown, "antigravity"}]
      assert ids.(CodingSupervisor.discovery()) == shipped
      assert {:ok, {_flags, children}} = CodingSupervisor.init([:discovery])
      assert Enum.map(children, & &1.id) == shipped

      for {harness, own} <- [
            {Harness.Codex, [CodexWatch]},
            {Harness.Claude, [{Shown, "claude"}]},
            {Harness.Antigravity, [{Shown, "antigravity"}]},
            {PencilHarness, [{Shown, "pencil"}]},
            {ChalkHarness, [{Shown, "chalk"}]},
            {PaperHarness, []}
          ],
          do: assert(ids.(CodingSupervisor.discovery(harnesses: [harness])) == [Index | own])
    end

    test "go by a name of their own, which an unknown harness has none of" do
      names = for harness <- Harnesses.all(), do: Shown.server(harness.name())
      assert names == Enum.uniq(names)
      assert_raise ArgumentError, fn -> Shown.server("cursor") end
    end
  end

  # The index passes a sign on to the process that asks the harness it came from.
  test "a sign that a process of it came or went reaches the process that asks it", ctx do
    ctx = Map.merge(ctx, listed(ctx))
    shown = asks(ctx)
    test = self()
    dir = Path.join(ctx.dir, "sessions")
    live = Path.join(ctx.dir, "live")
    for made <- [dir, live], do: File.mkdir_p!(made)

    watch = fn _source ->
      port = Port.open({:spawn_executable, "/bin/cat"}, [:binary, line: 8_192])
      send(test, {:watched, port})
      {:ok, [port]}
    end

    index =
      start_supervised!(
        {Index,
         name: nil,
         store: ctx.store,
         enabled?: fn -> true end,
         profile_mark: fn _source -> :unchanged end,
         watch: watch,
         scan: fn _source, _store, _opts -> {:ok, %{changed: 0, cursor: nil}} end}
      )

    source = Map.merge(ctx.source, %{dir: dir, live_dir: live})
    assert Index.activate(source, index) == :ok
    assert_receive {:watched, port}
    send(index, {port, {:data, {:eol, Path.join(live, "4242.json")}}})
    :sys.get_state(index)
    assert Map.values(:sys.get_state(shown).watched) == [live]
  end

  # --- the computer -----------------------------------------------------------

  # A granted folder with a session of Pencil's and one of Chalk's that their lists found, and
  # one of Paper's that Fermix started.
  defp listed(ctx) do
    c = CodeProjects.start!()
    test = self()
    {:ok, %{cwd: cwd, root: root}} = Folders.folder(c.dir, c.s, c.opts)
    place = %{cwd: cwd, root: root, folder_id: c.folder, project_id: c.project}

    for {vendor, id} <- [{"pencil", "one"}, {"paper", "crane"}, {"chalk", "slate"}] do
      source = Map.merge(c.source, %{vendor: vendor, account_id: "a"})
      found = Map.merge(%{native_id: id, title: id, agent: vendor, source: "desk"}, place)
      found = Map.merge(found, %{holder: "idle", updated_at: c.now - 600, archived: false})
      assert {:ok, :active} = catalog(c, {:activate, source})
      assert {:ok, 1} = catalog(c, {:delta, source, [found]})
    end

    opts = [
      harnesses: [Harness.Codex, Harness.Claude, PaperHarness, PencilHarness, ChalkHarness],
      active: registry(:unique),
      registry: registry(),
      tails: start_supervised!({DynamicSupervisor, strategy: :one_for_one}),
      vendor_opts: ctx.vendor_opts,
      total_memory_bytes: 2_147_483_648,
      prepare: fn task, _request, _opts ->
        send(test, {:prepared, task.agent})
        {:error, :stale_options}
      end
    ]

    source = Map.merge(c.source, %{vendor: "pencil", account_id: "a"})
    s = %{c.s | opts: Keyword.merge(c.s.opts, opts)}
    %{s: s, store: c.store, source: source, dir: cwd}
  end

  defp registry(keys \\ :duplicate) do
    name = :"third_holds_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: keys, name: name}, id: name)
    name
  end

  # Under the name it has in the tree. Its next look comes when the test sends it.
  defp asks(ctx, named \\ []) do
    opts = [
      harness: "pencil",
      store: ctx.store,
      registry: ctx.s.opts[:registry],
      task_supervisor: start_supervised!(Task.Supervisor),
      vendor_opts: ctx.vendor_opts,
      every_ms: 86_400_000
    ]

    start_supervised!({Shown, named ++ opts})
  end

  # It is asked in a process of its own: once that is gone, its answer is taken in.
  defp answered(shown) do
    assert_receive {:asked, reader}
    ref = Process.monitor(reader)
    assert_receive {:DOWN, ^ref, :process, ^reader, _}
    :sys.get_state(shown)
  end

  defp opened(ctx, native) do
    id = row!(ctx, native)["task_id"]
    assert {:ok, _} = Service.call(ctx.s, request(ctx.s, "open", %{"task_id" => id}))
    id
  end

  defp row(ctx, native), do: ctx |> row!(native) |> Map.take(["holder", "restriction"])

  defp row!(ctx, native) do
    assert {:ok, %{"rows" => rows}} = Service.call(ctx.s, request(ctx.s, "list"))
    assert %{} = Enum.find(rows, &(&1["title"] == native))
  end

  defp hold(ctx, native, word) do
    %{"agent" => vendor} = row!(ctx, native)
    source = Map.put(Map.take(ctx.source, [:home, :owner, :executor_id]), :vendor, vendor)
    earlier = System.os_time(:second) - 60
    assert :ok = Shown.take(source, {%{native => word}, earlier}, ctx.store, nil)
  end

  defp asked_anew(ctx) do
    chalk = Map.put(ctx.source, :vendor, "chalk")
    Shown.fresh("chalk", [chalk], [store: ctx.store] ++ ctx.s.opts)
  end

  defp sent(ctx, native, intent \\ "continue") do
    row = row!(ctx, native)

    fields = %{
      "intent" => intent,
      "task_id" => row["task_id"],
      "expected_rev" => row["revision"],
      "text" => "Count the pencils"
    }

    Service.call(ctx.s, request(ctx.s, "turn", fields))
  end

  defp released(found \\ []) do
    receive do
      :release -> released([:release | found])
    after
      0 -> found
    end
  end

  defp catalog(c, op), do: MachineStore.operation({:catalog, op}, server: c.store)
end
