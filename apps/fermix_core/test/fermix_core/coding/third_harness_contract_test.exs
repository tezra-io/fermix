defmodule FermixCore.Coding.ThirdHarnessContractTest do
  @moduledoc """
  What an app is told of a harness that came after the two every released app can send, and
  what it can do with it. An app says in its hello whether it can start a session of any
  harness it is told of (`agents_v` in the companion's `PROTOCOL.md`).
  """
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol
  alias FermixTestSupport.ChalkHarness
  alias FermixTestSupport.CodeProjects
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.PaperHarness
  alias FermixTestSupport.PencilHarness
  alias FermixTestSupport.ThirdHarness
  alias FermixTestSupport.WireSchema
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]

  @schema Application.app_dir(:fermix_core, "priv/companion/coding.schema.json")
          |> File.read!()
          |> Jason.decode!()

  @phone %{device: "phone", client: :phone, role: :primary, caller: :independent, owner: "main"}

  # A turn starts its own process and reads its folder: a busy machine takes seconds for each.
  @turn_ms 20_000

  setup do
    c = CodeProjects.start!()
    runtime = CodingDriver.options(worker: start_supervised!({WorkerManager, name: nil}))
    passive = fn v, _ -> %{vendor: v, state: :login_found, ready: false, recovery: :host} end
    known = [Harness.Codex, Harness.Claude, PaperHarness]
    more = [harnesses: known, passive: passive, total_memory_bytes: 64 * 1024 ** 3]
    opts = c.opts |> Keyword.merge(runtime) |> Keyword.merge(more)
    {:ok, _} = Registry.register(opts[:registry], {:index, c.s.home, c.s.owner}, :phone)
    %{c: c, opts: opts}
  end

  describe "an app that can start a session of any harness" do
    test "is told of each by the name to show, and of the home's own default", ctx do
      {s, hello} = opened(ctx, every_harness: true, default_agent: "paper")

      assert told(hello) ==
               [{"codex", "Codex"}, {"claude", "Claude Code"}, {"paper", "Paper Harness"}]

      assert hello.default_agent == "paper"
      assert {:ok, _scope, frame} = Service.targets(s)
      assert told(frame) == told(hello)
      assert asked(s) == ~w(claude codex paper)
    end

    # The first two take files and a new name. Antigravity takes files alone, Paper neither, and
    # Chalk a name alone.
    test "is told what a harness takes none of, wherever it is told of that harness", ctx do
      known = [Harness.Codex, Harness.Claude, Harness.Antigravity, PaperHarness, ChalkHarness]
      {s, hello} = opened(ctx, every_harness: true, harnesses: known)

      none = %{
        "codex" => %{},
        "claude" => %{},
        "antigravity" => %{"rename" => false},
        "paper" => %{"attachments" => false, "rename" => false},
        "chalk" => %{"attachments" => false}
      }

      assert %{"targets" => [%{"agents" => agents}]} = Protocol.wire(hello)
      assert takes_none(agents) == none
      assert {:ok, _scope, frame} = Service.targets(s)
      assert %{"targets" => [%{"agents" => ^agents}]} = Protocol.wire(frame)

      for {ask, more} <- [{"continue", %{"expected_rev" => 0}}, {"refresh", %{}}] do
        assert {:ok, %{"agents" => agents} = view} = Service.call(s, request(s, ask, more))
        assert errors(view, "coding_#{ask}_result") == []
        assert takes_none(agents) == none
      end

      for {name, words} <- none do
        check = request(s, "check", %{"agent" => name})
        assert {:ok, %{"vendor" => ^name} = agent} = Service.call(s, check)
        assert errors(agent, "coding_check_result") == []
        assert takes_none([agent]) == %{name => words}
      end
    end

    # Its module answers how it can be asked to shorten a session, where it can.
    test "is told how each can be asked to shorten a session, where it said that it can ask",
         ctx do
      how = %{"codex" => %{"words" => false}, "claude" => %{"words" => true}, "paper" => nil}

      for {word, said} <- [{[draws_compact: true], how}, {[], Map.new(how, &{elem(&1, 0), nil})}] do
        {s, hello} = opened(ctx, [every_harness: true] ++ word)
        words = fn agents -> Map.new(agents, &{&1["vendor"], &1["compact"]}) end
        assert %{"targets" => [%{"agents" => agents}]} = Protocol.wire(hello)
        assert words.(agents) == said
        assert {:ok, _scope, frame} = Service.targets(s)
        assert %{"targets" => [%{"agents" => ^agents}]} = Protocol.wire(frame)

        for {ask, more} <- [{"continue", %{"expected_rev" => 0}}, {"refresh", %{}}] do
          assert {:ok, %{"agents" => agents} = view} = Service.call(s, request(s, ask, more))
          assert errors(view, "coding_#{ask}_result") == []
          assert words.(agents) == said
        end

        for {name, answer} <- said do
          check = request(s, "check", %{"agent" => name})
          assert {:ok, %{"vendor" => ^name} = agent} = Service.call(s, check)
          assert errors(agent, "coding_check_result") == []
          assert agent["compact"] == answer
        end
      end
    end

    test "is offered no such thing of a session whose harness cannot be asked", ctx do
      {s, _hello} = opened(ctx, every_harness: true, draws_compact: true)
      id = start!(ctx, s)
      assert %{"allowed_actions" => actions, "revision" => rev} = row!(s, id)
      assert "turn" in actions and "compact" not in actions
      fields = %{"intent" => "compact", "task_id" => id, "expected_rev" => rev}

      for more <- [%{}, %{"text" => "Keep the crane"}] do
        ask = request(s, "turn", Map.merge(fields, more))
        assert {:error, :unsupported_operation} = Service.call(s, ask)
      end
    end

    # Its module says what a message that was written with one takes along, where there are any.
    # Antigravity's are known once a session of it said them, and it has them all the same.
    test "is told which lists commands, where it said that it offers them", ctx do
      known = [Harness.Codex, Harness.Claude, Harness.Antigravity, PaperHarness]
      lists = %{"codex" => true, "claude" => true, "antigravity" => true, "paper" => nil}

      for {word, said} <- [
            {[draws_commands: true], lists},
            {[], Map.new(lists, &{elem(&1, 0), nil})}
          ] do
        {s, hello} = opened(ctx, [every_harness: true, harnesses: known] ++ word)
        told = fn agents -> Map.new(agents, &{&1["vendor"], &1["commands"]}) end
        assert %{"targets" => [%{"agents" => agents}]} = Protocol.wire(hello)
        assert told.(agents) == said

        for {ask, more} <- [{"continue", %{"expected_rev" => 0}}, {"refresh", %{}}] do
          assert {:ok, %{"agents" => agents} = view} = Service.call(s, request(s, ask, more))
          assert errors(view, "coding_#{ask}_result") == []
          assert told.(agents) == said
        end

        for {name, answer} <- said do
          check = request(s, "check", %{"agent" => name})
          assert {:ok, %{"vendor" => ^name} = agent} = Service.call(s, check)
          assert errors(agent, "coding_check_result") == []
          assert agent["commands"] == answer
        end
      end
    end

    # Its module says that its sessions can work in more folders than their own, where they can,
    # and whether one can be taken away again.
    test "is told whose sessions can work in more folders, where it said that it shows them",
         ctx do
      known = [Harness.Codex, Harness.Claude, Harness.Antigravity, PaperHarness]
      how = Map.new(~w(codex claude), &{&1, %{"remove" => true}})
      how = Map.merge(how, %{"antigravity" => %{"remove" => false}, "paper" => nil})

      for {word, said} <- [{[draws_folders: true], how}, {[], Map.new(how, &{elem(&1, 0), nil})}] do
        {s, hello} = opened(ctx, [every_harness: true, harnesses: known] ++ word)
        told = fn agents -> Map.new(agents, &{&1["vendor"], &1["folders"]}) end
        assert %{"targets" => [%{"agents" => agents}]} = Protocol.wire(hello)
        assert told.(agents) == said

        for {ask, more} <- [{"continue", %{"expected_rev" => 0}}, {"refresh", %{}}] do
          assert {:ok, %{"agents" => agents} = view} = Service.call(s, request(s, ask, more))
          assert errors(view, "coding_#{ask}_result") == []
          assert told.(agents) == said
        end

        for {name, answer} <- said do
          check = request(s, "check", %{"agent" => name})
          assert {:ok, %{"vendor" => ^name} = agent} = Service.call(s, check)
          assert errors(agent, "coding_check_result") == []
          assert agent["folders"] == answer
        end
      end
    end

    # Its module says that its sessions can go back to an earlier message, where they can.
    test "is told whose sessions can go back, where it said that it offers that", ctx do
      how = Map.new(~w(codex claude), &{&1, Protocol.wire(Harnesses.rewind(&1))})
      how = Map.put(how, "paper", nil)

      for {word, said} <- [{[draws_rewind: true], how}, {[], Map.new(how, &{elem(&1, 0), nil})}] do
        {s, hello} = opened(ctx, [every_harness: true] ++ word)
        told = fn agents -> Map.new(agents, &{&1["vendor"], &1["rewind"]}) end
        assert %{"targets" => [%{"agents" => agents}]} = Protocol.wire(hello)
        assert told.(agents) == said

        for {name, answer} <- said do
          check = request(s, "check", %{"agent" => name})
          assert {:ok, %{"vendor" => ^name} = agent} = Service.call(s, check)
          assert errors(agent, "coding_check_result") == []
          assert agent["rewind"] == answer
        end
      end
    end

    # Its module says that a session of it can work toward a goal.
    test "is told whose sessions can be given a goal, where it said that it offers that", ctx do
      all = Map.new(~w(codex claude paper), &{&1, if(Harnesses.can?(&1, :goal), do: true)})
      assert true in Map.values(all)

      for {word, said} <- [
            {[draws_goal: true], all},
            {[], Map.new(all, &{elem(&1, 0), nil})}
          ] do
        {s, hello} = opened(ctx, [every_harness: true] ++ word)
        told = fn agents -> Map.new(agents, &{&1["vendor"], &1["goal"]}) end
        assert %{"targets" => [%{"agents" => agents}]} = Protocol.wire(hello)
        assert told.(agents) == said

        for {name, answer} <- said do
          check = request(s, "check", %{"agent" => name})
          assert {:ok, %{"vendor" => ^name} = agent} = Service.call(s, check)
          assert errors(agent, "coding_check_result") == []
          assert agent["goal"] == answer
        end
      end
    end

    test "gives no goal to a session whose harness has none, nor goes on with one there", ctx do
      {s, _hello} = opened(ctx, every_harness: true, draws_goal: true)
      id = start!(ctx, s)
      row = row!(s, id)
      refute "goal" in row["allowed_actions"]
      fields = %{"task_id" => id, "expected_rev" => row["revision"]}

      aim = %{
        "intent" => "continue",
        "text" => "Sort the shelf",
        "goal" => %{"token_limit" => nil}
      }

      for {type, more} <- [
            {"turn", aim},
            {"turn", %{"intent" => "resume_goal"}},
            {"goal", %{"action" => "pause"}}
          ] do
        ask = request(s, type, Map.merge(fields, more))
        assert {:error, :unsupported_operation} = Service.call(s, ask)
      end

      refute is_map_key(row!(s, id), "goal")
    end

    test "cannot go back in a session whose harness has no way to, nor copy it from there", ctx do
      {s, _hello} = opened(ctx, every_harness: true, draws_rewind: true)
      id = start!(ctx, s)
      fields = %{"task_id" => id, "expected_rev" => row!(s, id)["revision"]}
      fields = Map.merge(fields, %{"text" => "Fold it", "before_item_id" => "item_31"})

      for intent <- ~w(continue fork) do
        ask = request(s, "turn", Map.put(fields, "intent", intent))
        assert {:error, :unsupported_operation} = Service.call(s, ask)
      end
    end

    test "is refused the commands of one that lists none, in a folder and in a session", ctx do
      {s, _hello} = opened(ctx, every_harness: true, draws_commands: true)
      id = start!(ctx, s)
      folder = %{"agent" => "paper", "folder_id" => ctx.c.folder}

      for named <- [folder, Map.put(folder, "task_id", id)],
          do:
            assert(
              {:error, :unsupported_operation} = Service.call(s, request(s, "commands", named))
            )
    end

    # Its module answers the question, and that is all it took: nothing else in the tree
    # knows that it has a plan. Pencil's answers none.
    test "is told what is left of the plan of any harness that can say so", ctx do
      opts = Keyword.delete(ctx.opts, :ask_usage)
      opts = Keyword.update!(opts, :harnesses, &(&1 ++ [PencilHarness]))
      {s, _hello} = opened(%{ctx | opts: opts}, every_harness: true, draws_usage: true)
      s = ThirdHarness.computer(s, s.opts[:os_home], "exit 1", worker: s.opts[:worker])
      check = &Service.call(s, request(s, "check", %{"agent" => &1}))
      assert {:ok, %{"ready" => true, "usage" => usage} = paper} = check.("paper")
      assert errors(paper, "coding_check_result") == []
      assert %{"state" => "read", "read_at" => at, "limits" => [day]} = usage
      assert is_integer(at)
      assert day == %{"length" => "Day", "used" => 80, "mark" => "close"}
      menus = &ThirdHarness.options!(s, %{"agent" => &1, "folder_id" => ctx.c.folder})
      assert menus.("paper")["usage"] == usage

      assert {:ok, %{"ready" => true} = pencil} = check.("pencil")
      for view <- [pencil, menus.("pencil")], do: refute(is_map_key(view, "usage"))
    end

    test "starts one of the third", ctx do
      {s, _hello} = opened(ctx, every_harness: true)
      assert %{"agent" => "paper", "last_result" => "completed"} = row!(s, start!(ctx, s))
    end
  end

  describe "an app that says nothing of the harnesses it can start" do
    test "is told of the two every app knows, wherever a harness is told", ctx do
      {s, hello} = opened(ctx, [])
      assert told(hello) == [{"codex", "Codex"}, {"claude", "Claude Code"}]
      assert {:ok, _scope, frame} = Service.targets(s)
      assert told(frame) == told(hello)
      assert asked(s) == ~w(claude codex)
    end

    # It could not send that name, and one that starts on the default would wait for good.
    test "is given no default it is not told of", ctx do
      assert {_, %{default_agent: nil}} = opened(ctx, default_agent: "paper")
      assert {_, %{default_agent: "claude"}} = opened(ctx, default_agent: "claude")
      assert {_, %{default_agent: nil}} = opened(ctx, default_agent: nil)
    end

    test "still lists and reads a session of the third, by its name", ctx do
      {owner, _hello} = opened(ctx, every_harness: true)
      id = start!(ctx, owner)
      {s, _hello} = opened(ctx, [])
      assert row!(s, id)["agent"] == "paper"
      assert {:ok, view} = Service.call(s, request(s, "open", %{"task_id" => id}))
      assert view["agent"] == "paper"
      assert errors(view, "coding_open_result") == []
    end
  end

  # What the home says to an app that connects, as `open` is given it, and its scope.
  defp opened(ctx, more) do
    assert {:ok, s, hello} = Service.open(@phone, Keyword.merge(ctx.opts, more))
    frame = Map.merge(hello, %{type: "coding_hello", primary_epoch: 1})
    assert errors(Protocol.wire(frame), "coding_hello") == []
    {s, hello}
  end

  defp told(%{targets: [%{agents: agents}]}), do: Enum.map(agents, &{&1.vendor, &1.label})

  # By its name, what each harness's entry says of what it takes.
  defp takes_none(agents),
    do: Map.new(agents, &{&1["vendor"], Map.take(&1, ~w(attachments rename))})

  # The harnesses a Continue and a refresh say the computer has.
  defp asked(s) do
    assert {:ok, first} = Service.call(s, request(s, "continue", %{"expected_rev" => 0}))
    assert errors(first, "coding_continue_result") == []
    assert {:ok, again} = Service.call(s, request(s, "refresh"))
    assert errors(again, "coding_refresh_result") == []

    assert [names, names] =
             for(view <- [first, again], do: Enum.map(view["agents"], & &1["vendor"]))

    names
  end

  defp start!(ctx, s) do
    sheet = [%{type: "sheet", id: "s-1", by: "folder-2"}, %{type: "folding", turn: "f-1"}]

    said =
      Enum.map_join(sheet ++ [%{type: "folded"}], "\n", &"printf '%s\\n' '#{Jason.encode!(&1)}'")

    s = ThirdHarness.computer(s, s.opts[:os_home], said, worker: s.opts[:worker])
    check = request(s, "check", %{"agent" => "paper"})
    assert {:ok, %{"vendor" => "paper", "ready" => true} = ready} = Service.call(s, check)
    assert errors(ready, "coding_check_result") == []

    fields = %{"intent" => "start", "agent" => "paper", "folder_id" => ctx.c.folder}
    menus = ThirdHarness.options!(s, fields)
    turn = Map.merge(fields, %{"expected_rev" => 0, "text" => "Fold a crane"})
    asked = request(s, "turn", ThirdHarness.chosen(turn, menus))
    assert {:ok, %{"task_id" => id}} = Service.call(s, asked)
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    id
  end

  defp row!(s, id) do
    assert {:ok, %{"rows" => rows} = page} = Service.call(s, request(s, "list"))
    assert errors(page, "coding_list_result") == []
    assert %{} = Enum.find(rows, &(&1["task_id"] == id))
  end

  defp errors(value, name), do: WireSchema.errors(value, WireSchema.ref(name), @schema)
end
