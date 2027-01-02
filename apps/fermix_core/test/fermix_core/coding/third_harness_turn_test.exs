defmodule FermixCore.Coding.ThirdHarnessTurnTest do
  @moduledoc """
  A turn of a harness that nothing else in the tree names, through the real store, the
  real live owner and the real worker, with a script in its program's place.
  """
  use ExUnit.Case, async: true

  alias FermixCoding.SessionMessage
  alias FermixCore.Coding.Executor.Attachments
  alias FermixCore.Coding.Executor.Delivery
  alias FermixCore.Coding.Executor.Execution
  alias FermixCore.Coding.Executor.Files
  alias FermixCore.Coding.Executor.Grant
  alias FermixCore.Coding.Executor.Options
  alias FermixCore.Coding.Executor.SessionDoor
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Home.Sync
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.CodeProjects
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.PaperHarness
  alias FermixTestSupport.PencilHarness
  alias FermixTestSupport.ThirdHarness
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]

  # A turn starts its own process and reads its folder: a busy machine takes
  # seconds for each.
  @turn_ms 20_000

  # What a shell, or a program that reads its options, would make something else of.
  @hard "--fold \"it\" 'twice' $(touch taken) `touch taken`; touch taken\nthen \\n *"

  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup ctx do
    c = CodeProjects.start!()
    runtime = CodingDriver.options(worker: ctx.worker)
    known = [Harness.Codex, Harness.Claude, PaperHarness, PencilHarness]
    # Room for two sessions at once, whatever the computer has.
    more = [harnesses: known, total_memory_bytes: 64 * 1024 ** 3]
    opts = c.s.opts |> Keyword.merge(runtime) |> Keyword.merge(more)
    s = %{c.s | opts: opts}
    {:ok, _} = Registry.register(opts[:registry], {:index, s.home, s.owner}, :phone)

    for vendor <- ["paper", "pencil"] do
      source = Map.merge(c.source, %{vendor: vendor, account_id: "a"})
      operation = {:catalog, {:activate, source}}
      assert {:ok, :active} = MachineStore.operation(operation, server: c.store)
    end

    %{s: s, c: c, store: c.store, dir: c.dir, folder: c.folder, home: c.s.opts[:os_home]}
  end

  describe "a turn whose program runs once" do
    test "runs with its message as it was written, through its own driver", ctx do
      gate = gate(ctx, "gate")

      ctx =
        program(ctx, """
        #{command()}
        cat > told
        #{print(%{type: "sheet", id: "s-9", by: "from its errors"})} >&2
        #{sheet("s-1")}
        #{print(%{type: "commandExecution", id: "c1", command: "ls", aggregatedOutput: "none"})}
        #{print(%{type: "agentMessage", id: "m1", text: "A crane."})}
        IFS= read -r passed < gate
        #{print(%{type: "folded"})}
        """)

      id = start!(ctx, "paper", @hard)
      items = live!(ctx, id, &Enum.any?(&1, fn item -> item["kind"] == "reply" end))
      assert %{"text" => "A crane."} = Enum.find(items, &(&1["kind"] == "reply"))
      # Codex's reader takes the same records, and calls them `c1` and `m1`.
      ids = for %{"item_id" => item} when is_binary(item) <- items, do: item
      assert ids == ["sheet-c1", "sheet-m1"]
      open = CodingDriver.open_gate(gate)
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      File.close(open)

      assert commands(ctx) == [["fold", "--", @hard]]
      assert File.read!(Path.join(ctx.dir, "told")) == ""
      refute File.exists?(Path.join(ctx.dir, "taken"))
      view = view!(ctx, id)
      assert %{"last_result" => "completed", "failure" => nil, "model" => "folder-2"} = view

      # The session it named is the one the next turn goes on in.
      ctx = program(ctx, folded("s-1"))
      continue!(ctx, id, "Now unfold it")
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      assert List.last(commands(ctx)) == ["fold", "--onto", "s-1", "--", "Now unfold it"]
    end

    # Its harness has no permissions to choose from, so an app shows no control for them and
    # names none. The revision of the menus it read is all a turn says of them.
    test "starts and goes on with no permission named", ctx do
      ctx = program(ctx, folded("s-1"))
      fresh = started(ctx, "paper", "Fold a crane")
      turn = Map.put(fresh, "policy_revision", unchosen!(ctx, fresh))
      assert {:ok, %{"task_id" => id}} = Service.call(ctx.s, request(ctx.s, "turn", turn))
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms

      row = row!(ctx, id)
      turn = %{"intent" => "continue", "task_id" => id, "expected_rev" => row["revision"]}
      said = %{"text" => "And another", "policy_revision" => unchosen!(ctx, row)}
      turn = Map.merge(turn, said)
      assert {:ok, %{"task_id" => ^id}} = Service.call(ctx.s, request(ctx.s, "turn", turn))
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms

      assert commands(ctx) == [
               ["fold", "--", "Fold a crane"],
               ["fold", "--onto", "s-1", "--", "And another"]
             ]
    end

    # The program is told nothing once it runs, so all that can be done with it is to end it.
    test "takes no steer, and is stopped by its end", ctx do
      gate(ctx, "gate")
      ctx = program(ctx, sheet("s-1") <> "\nIFS= read -r passed < gate")
      id = start!(ctx, "paper", "Fold a crane")
      assert_receive {:coding_activity, _, ^id, :running}, @turn_ms
      assert row!(ctx, id)["allowed_actions"] == ["open", "history", "cancel"]
      view = view!(ctx, id)
      turn = %{"task_id" => id, "turn_id" => view["turn_id"], "expected_rev" => view["revision"]}

      steer = Map.put(turn, "text", "A smaller one")

      assert Service.call(ctx.s, request(ctx.s, "steer", steer)) ==
               {:error, :steering_unavailable}

      assert {:ok, %{"status" => "stopping"}} =
               Service.call(ctx.s, request(ctx.s, "cancel", turn))

      assert_receive {:coding_activity, _, ^id, :interrupted}, @turn_ms
      assert %{"last_result" => "stopped", "failure" => "owner_stop"} = view!(ctx, id)
    end

    test "fails where its program is not there, and the log says so", ctx do
      ctx = program(ctx, command())
      cli = ThirdHarness.path(ctx.home)
      ctx = %{ctx | s: before_launch(ctx.s, fn -> File.rename!(cli, cli <> "-gone") end)}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          id = start!(ctx, "paper", "Fold a crane")
          assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
          assert %{"last_result" => "failed", "failure" => "launch_failed"} = view!(ctx, id)
        end)

      assert log =~ "failed launch_failed: "
      assert log =~ "cli_unavailable"
    end

    test "takes no file with its message, and makes no copy of one", ctx do
      copy = fn id -> flunk("copied #{id}") end
      files = [attachments: %{max_bytes: 20_971_520, copy: copy}]
      ctx = program(%{ctx | s: %{ctx.s | opts: ctx.s.opts ++ files}}, command())
      File.mkdir_p!(Attachments.copies_dir(ctx.s.opts))
      asked = chosen(ctx, started(ctx, "paper", "Fold this"))
      asked = Map.put(asked, "attach_ids", ["shot_01"])

      assert Service.call(ctx.s, request(ctx.s, "turn", asked)) ==
               {:error, :attachments_unsupported}

      assert commands(ctx) == []
    end

    # Another session's message is not told apart from the owner's by the program, so it is
    # read once the program runs with it, and never sent a second time.
    test "is sent another session's message once, though it says nothing of it", ctx do
      {id, other} = written(ctx, "Is the crane done?")
      ctx = program(ctx, "#{command()}\nexit 0")
      start_supervised!({Delivery, [name: nil, store: ctx.store] ++ ctx.s.opts})
      assert_receive {:coding_activity, _, ^id, :unknown}, @turn_ms
      assert [_first, ["fold", "--onto", "s-1", "--", sent]] = commands(ctx)
      assert {:ok, %{text: "Is the crane done?", from: from}} = SessionMessage.read(sent)
      assert from.task_id == other
      :ok = stop_supervised!(Delivery)
      assert left(ctx, id) == []
    end

    # Nobody knows by then whether the program had started with it.
    test "is not sent it again where its launch took too long", ctx do
      {id, _other} = written(ctx, "Is the crane done?")
      worker = start_supervised!({WorkerManager, name: nil}, id: :slow)
      ctx = program(ctx, "#{command()}\nexit 0")
      {:ok, waits} = MachineStore.operation({:message, {:next, id}}, server: ctx.store)
      opts = Keyword.merge(ctx.s.opts, store: ctx.store, worker: worker)
      assert {:ok, slow} = Grant.resume(waits.binding, opts)
      message = %{message_id: waits.message_id, task_id: id, text: waits.text}
      slow = before_launch(slow, fn -> :ok = :sys.suspend(worker) end)
      assert {:ok, _receipt} = Execution.message(slow, message)
      live = owner!(ctx, id)
      send(live, {:handshake, :sys.get_state(live).handshake})
      :ok = :sys.resume(worker)
      assert_receive {:coding_activity, _, ^id, :unknown}, @turn_ms
      assert %{"last_result" => "unknown", "failure" => "handshake_timeout"} = view!(ctx, id)
      assert left(ctx, id) == []
    end

    # A build's message carries its specification, which no message on its own can match.
    test "does not start with a message longer than a program starts with", ctx do
      ctx = program(ctx, command())
      File.write!(Path.join(ctx.dir, "plan.md"), String.duplicate("Fold it. ", 15_000))
      build = built(ctx, "plan.md")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, %{"task_id" => id}} = Service.call(ctx.s, request(ctx.s, "turn", build))
          assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
          assert %{"last_result" => "failed", "failure" => "launch_failed"} = view!(ctx, id)
        end)

      assert log =~ "message_too_long"
      assert commands(ctx) == []

      File.write!(Path.join(ctx.dir, "plan.md"), "Fold it.")
      build = built(ctx, "plan.md")
      ctx = program(ctx, folded("s-1"))
      assert {:ok, %{"task_id" => id}} = Service.call(ctx.s, request(ctx.s, "turn", build))
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      assert [["fold", "--", text]] = commands(ctx)
      assert text =~ ~r/\AFold the plan\n\nApproved specification .*\n"Fold it\."\z/s
    end
  end

  describe "a program that ends without a result" do
    # Where its harness says the turn may go on elsewhere, nobody knows how it ended:
    # with its message as good as with its session, since it was started with it.
    test "leaves its turn unknown where its harness says so", ctx do
      for said <- ["exit 0", sheet("s-1") <> "\nexit 0"] do
        ctx = program(ctx, "#{command()}\n#{said}")
        id = start!(ctx, "paper", "Fold a crane")
        assert_receive {:coding_activity, _, ^id, :unknown}, @turn_ms
        view = view!(ctx, id)
        assert %{"last_result" => "unknown", "failure" => "incomplete_result"} = view
        assert List.last(commands(ctx)) == ["fold", "--", "Fold a crane"]
      end
    end

    # Its error output says why, in no words that Fermix knows, and what it wrote last says
    # most: of more than an app is sent, the end is kept.
    test "is shown with what it said last, and with nothing where it said nothing", ctx do
      shown = fn ctx, vendor, outcome ->
        id = start!(ctx, vendor, "Fold a crane")
        assert_receive {:coding_activity, _, ^id, ^outcome}, @turn_ms
        assert %{"failure" => "incomplete_result"} = view = view!(ctx, id)
        view["vendor_message"]
      end

      hidden = "The fold key is [REDACTED:openai]. Buy new paper, then fold again."
      said = "The fold key is sk-Zq8xVb2LmT4wRy7uNc5Pk1.\nBuy new paper,\n\tthen fold again."
      ctx = program(ctx, "printf '%s\\n' '#{said}' >&2\nexit 1")
      assert shown.(ctx, "paper", :unknown) == hidden

      ctx = program(ctx, "#{hear("opened")}\nprintf '%s\\n' '#{said}' >&2\nexit 1")
      assert shown.(ctx, "pencil", :failed) == hidden

      long = "First. " <> String.duplicate("é", 400) <> " Last"
      ctx = program(ctx, "printf '%s\\n' '#{long}' >&2\nexit 1")
      kept = shown.(ctx, "paper", :unknown)
      assert kept == String.duplicate("é", 247) <> " Last"
      assert byte_size(kept) == 499

      ctx = program(ctx, "exit 1")
      assert shown.(ctx, "paper", :unknown) == nil
    end

    # The desk's language is JSON: anything else is the program talking to a person.
    test "ends its turn with a line no driver can read, as it was said", ctx do
      line = "The fold key is sk-Zq8xVb2LmT4wRy7uNc5Pk1. Buy new paper, then fold again."
      rest = "#{hear("never")}"

      for {vendor, first} <- [{"paper", ":"}, {"pencil", hear("opened")}] do
        ctx = program(ctx, "#{first}\nprintf '%s\\n' '#{line}' 'More paper'\n#{rest}")
        id = start!(ctx, vendor, "Fold a crane")
        assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
        view = view!(ctx, id)
        assert %{"last_result" => "failed", "failure" => "invalid_event"} = view

        assert view["vendor_message"] ==
                 "The fold key is [REDACTED:openai]. Buy new paper, then fold again."
      end
    end

    # One that says nothing for so long is ended, with its message as good as read.
    test "leaves its turn unknown where it named no session in time", ctx do
      [ready, _] = for name <- ~w(ready gate), do: gate(ctx, name)
      ctx = program(ctx, "echo > ready\nIFS= read -r passed < gate")
      id = start!(ctx, "paper", "Fold a crane")
      {:ok, runs} = :file.open(ready, [:read, :raw])
      :ok = :file.close(runs)
      live = owner!(ctx, id)
      send(live, {:handshake, :sys.get_state(live).handshake})
      assert_receive {:coding_activity, _, ^id, :unknown}, @turn_ms
      assert %{"last_result" => "unknown", "failure" => "handshake_timeout"} = view!(ctx, id)
    end

    # Its end was seen, so nothing holds the session or its folder.
    test "leaves its session free to go on in", ctx do
      ctx = program(ctx, "#{command()}\n#{sheet("s-1")}\nexit 0")
      id = start!(ctx, "paper", "Fold a crane")
      assert_receive {:coding_activity, _, ^id, :unknown}, @turn_ms

      ctx = program(ctx, folded("s-1"))
      continue!(ctx, id, "Go on")
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      assert List.last(commands(ctx)) == ["fold", "--onto", "s-1", "--", "Go on"]
      assert %{"last_result" => "completed"} = view!(ctx, id)
    end

    test "fails its turn of the harnesses Fermix ships, and of any other that says so", ctx do
      for vendor <- ["claude", "codex"] do
        prepare = CodingDriver.provider(vendor, [:handshake, :started, {:exit, 0}])
        id = start!(planned(ctx, prepare), vendor, "Fold a crane")
        assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
        assert %{"last_result" => "failed", "failure" => "incomplete_result"} = view!(ctx, id)
      end

      ctx =
        program(ctx, "#{hear("opened")}\n#{print(%{did: "sit", desk: "d-1"})}\n#{hear("heard")}")

      id = start!(ctx, "pencil", "Draw a crane")
      assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
      assert %{"last_result" => "failed", "failure" => "incomplete_result"} = view!(ctx, id)
    end
  end

  describe "a turn whose program stays up" do
    test "is spoken with through its own driver, start to end", ctx do
      gate = gate(ctx, "gate")

      ctx =
        program(ctx, """
        #{command()}
        #{hear("opened")}
        #{print(%{did: "sit", desk: "d-1"})}
        #{hear("heard")}
        #{print(%{did: "draw", turn: "t-1"})}
        #{hear("heard")}
        ref=${line#*'"ref":"'}
        printf '{"did":"add","ref":"%s"}\\n' "${ref%%'"'*}"
        IFS= read -r passed < gate
        #{print(%{did: "done"})}
        """)

      id = start!(ctx, "pencil", @hard)
      assert_receive {:coding_activity, _, ^id, :running}, @turn_ms
      live!(ctx, id, &(&1 != []))
      assert row!(ctx, id)["allowed_actions"] == ["open", "history", "cancel", "steer"]
      view = view!(ctx, id)
      turn = %{"task_id" => id, "turn_id" => view["turn_id"], "expected_rev" => view["revision"]}
      steer = Map.put(turn, "text", "A smaller one")
      assert {:ok, %{"accepted" => true}} = Service.call(ctx.s, request(ctx.s, "steer", steer))
      open = CodingDriver.open_gate(gate)
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      File.close(open)

      assert commands(ctx) == [["sit"]]
      assert [%{"do" => "sit", "with" => with}] = said(ctx, "opened")
      assert Map.take(with, ["door", "tools"]) == %{}
      assert [%{"do" => "draw", "text" => @hard}, %{"do" => "add"} = add] = said(ctx, "heard")
      assert add["text"] == "A smaller one"
    end

    # What the owner picks in the menus, which are in the harness's own words, is what its
    # program runs with, now and on the next turn.
    test "runs on what was chosen in its menus, and goes on with it", ctx do
      drawn = """
      #{command()}
      #{hear("opened")}
      #{print(%{did: "sit", desk: "d-1", side: "both"})}
      #{hear("heard")}
      #{print(%{did: "done"})}
      """

      ctx = program(ctx, drawn)
      fields = started(ctx, "pencil", "Draw a crane")
      view = ThirdHarness.options!(ctx.s, fields)
      %{"models" => [%{"efforts" => [_, firm]} = hard, _], "permissions" => [_, _, both]} = view

      picked = %{
        "model_id" => hard["id"],
        "effort_id" => firm["id"],
        "permission_id" => both["id"]
      }

      turn = fields |> Map.merge(picked) |> ThirdHarness.chosen(view)
      assert {:ok, %{"task_id" => id}} = Service.call(ctx.s, request(ctx.s, "turn", turn))
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      assert view!(ctx, id)["mode"] == "both"
      row = row!(ctx, id)
      assert %{"source" => "session"} = now = ThirdHarness.options!(ctx.s, row)
      %{"permissions" => [_, _, %{"id" => still}]} = now
      assert now["selected_permission_id"] == still

      continue!(ctx, id, "And another")
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      assert [%{"with" => first}, %{"with" => second}] = said(ctx, "opened")
      assert {first["model"], first["effort"]} == {"2H", "firm"}
      assert first["permissions"] == %{"side" => "both"}
      assert second["permissions"] == %{"side" => "both"}
    end

    # The next menu is made of it, so its driver is at fault, and the turn's message stays here.
    test "is not run where what its program offers to choose from has no form", ctx do
      offers = fn task, _request, _opts ->
        bound = print(%{type: "bound", native_id: "p-1", offer: [%{kind: "model"}]})
        script = Enum.join([hear("opened"), bound, hear("heard")], "\n")
        program = %{program: "/bin/sh", argv: ["-c", script], env: %{}, cwd: task.cwd}
        {:ok, Map.put(program, :launch, CodingDriver.stays_up())}
      end

      id = start!(planned(ctx, offers), "paper", "Fold a crane")
      assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
      assert %{"failure" => "invalid_event"} = view!(ctx, id)
    end

    # It is spoken with, so its launch could take one: it is its harness that says nothing
    # of the pictures it reads.
    test "is given no picture where its harness says nothing of them", ctx do
      copy = fn id -> flunk("copied #{id}") end
      files = [attachments: %{max_bytes: 20_971_520, copy: copy}]
      ctx = program(%{ctx | s: %{ctx.s | opts: ctx.s.opts ++ files}}, command())
      File.mkdir_p!(Attachments.copies_dir(ctx.s.opts))
      asked = chosen(ctx, started(ctx, "pencil", "Draw this"))
      asked = Map.put(asked, "attach_ids", ["shot_01"])

      assert Service.call(ctx.s, request(ctx.s, "turn", asked)) ==
               {:error, :attachments_unsupported}

      assert commands(ctx) == []
    end

    # Such a program can be launched with its message too, and is told only what comes after.
    test "is sent its next message where its launch had the first", ctx do
      stays = print(%{did: "done", stays: true})

      script = """
      #{command()}
      #{hear("opened")}
      #{print(%{did: "sit", desk: "d-1"})}
      #{print(%{did: "draw", turn: "t-1"})}
      #{stays}
      #{hear("heard")}
      #{print(%{did: "draw", turn: "t-2"})}
      #{stays}
      #{hear("heard")}
      """

      ctx = program(ctx, script, pencil_message: :argument)
      id = start!(ctx, "pencil", @hard)
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      # Its turn's end is published before it takes the next one.
      assert %{rest: {:idle, _}} = :sys.get_state(owner!(ctx, id))
      continue!(ctx, id, "And the next")
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms

      assert commands(ctx) == [["sit", @hard]]
      assert [%{"do" => "sit"}] = said(ctx, "opened")
      assert said(ctx, "heard") == [%{"do" => "draw", "text" => "And the next"}]
    end
  end

  # Pencil's program stays up between two messages and says its tricks whenever they change.
  describe "the tricks that a session kept between two messages says" do
    setup ctx, do: put_in(ctx.s.opts[:draws_commands], true)

    test "are the folder's from then on, however long the list is", ctx do
      few = [%{name: "shade", description: "Shade with the side"}]
      many = for n <- 1..400, do: %{name: "row-#{n}", description: "Count the crates of row #{n}"}

      {ctx, id, gate} =
        resting(ctx, print(%{did: "list", tricks: few}), print(%{did: "list", tricks: many}))

      told!(ctx)
      assert [%{"name" => "shade", "insert" => "%shade ", "kind" => "skill"}] = tricks(ctx)

      # The worker passes more than 16 KB on in parts.
      assert byte_size(Jason.encode!(many)) > 16_384
      owner = owner!(ctx, id)
      open = CodingDriver.open_gate(gate)
      told!(ctx)
      File.close(open)
      assert Enum.map(tricks(ctx), & &1["name"]) == Enum.map(many, & &1.name)
      assert %{rest: {:idle, _}} = :sys.get_state(owner)

      continue!(ctx, id, "And the next")
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      assert commands(ctx) == [["sit"]]
      refute_received {:coding_commands, _, _, _}
    end

    # The first part of its line is in, and the rest comes once the next message is on its way.
    test "can come as the next message does, which runs all the same", ctx do
      {ctx, id, gate} = resting(ctx, ":", ":")
      owner = owner!(ctx, id)
      %{stream: %{ref: ref}} = :sys.get_state(owner)
      listed = [%{name: "shade", description: "Shade with the side"}]
      line = Jason.encode!(%{type: "commands_changed", listed: listed}) <> "\n"
      {first, rest} = String.split_at(line, 40)

      send(owner, {:command_host_data, ref, first})
      assert %{rest: {:idle, _}} = :sys.get_state(owner)
      continue!(ctx, id, "And the next")
      send(owner, {:command_host_data, ref, rest})
      open = CodingDriver.open_gate(gate)
      assert_receive {:coding_activity, _, ^id, outcome} when outcome != :running, @turn_ms
      File.close(open)
      told!(ctx)
      assert {outcome, commands(ctx)} == {:completed, [["sit"]]}
      assert [%{"name" => "shade"}] = tricks(ctx)
    end

    for {what, line} <- [
          {"ended and is none", "{\"type\":\n"},
          {"has no list in it", ~s({"type":"commands_changed","listed":"shade"}\n)},
          {"is longer than any", :long}
        ] do
      test "are not waited for in a line that #{what}", ctx do
        {ctx, id, _gate} = resting(ctx, ":", ":")
        owner = owner!(ctx, id)
        %{stream: %{ref: ref}} = :sys.get_state(owner)
        ended = Process.monitor(owner)
        send(owner, {:command_host_data, ref, line(unquote(line))})
        assert_receive {:DOWN, ^ended, :process, ^owner, :normal}, @turn_ms
      end
    end

    defp line(:long), do: "\"" <> String.duplicate(String.duplicate("n", 1_024), 1_024)
    defp line(text), do: text

    # A session whose first turn is done and whose program `opening` ran in. Once its gate is
    # open it runs `resting`, and takes the next message.
    defp resting(ctx, opening, resting) do
      gate = gate(ctx, "gate")

      ctx =
        program(ctx, """
        #{command()}
        #{hear("opened")}
        #{print(%{did: "sit", desk: "d-1"})}
        #{opening}
        #{hear("heard")}
        #{print(%{did: "draw", turn: "t-1"})}
        #{print(%{did: "done", stays: true})}
        IFS= read -r passed < gate
        #{resting}
        #{hear("heard")}
        #{print(%{did: "draw", turn: "t-2"})}
        #{print(%{did: "done", stays: true})}
        IFS= read -r never
        """)

      id = start!(ctx, "pencil", "Draw a crane")
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      # Its turn's end is published before it rests.
      assert %{rest: {:idle, _}} = :sys.get_state(owner!(ctx, id))
      {ctx, id, gate}
    end

    defp told!(ctx) do
      folder = ctx.folder
      assert_receive {:coding_commands, _, "pencil", ^folder}, @turn_ms
    end

    defp tricks(ctx) do
      ask = request(ctx.s, "commands", %{"agent" => "pencil", "folder_id" => ctx.folder})
      assert {:ok, %{"commands" => entries}} = Service.call(ctx.s, ask)
      entries
    end
  end

  describe "the tools Fermix gives a session" do
    # A harness that has no way to call them is told of none. Codex's is the engine's
    # own listener, and its key.
    test "are not those of another harness", ctx do
      start_supervised!({SessionDoor, name: nil, registry: ctx.s.opts[:registry]})
      assert SessionDoor.open(registry: ctx.s.opts[:registry])

      id = start!(planned(ctx, &spoken/3), "pencil", "Count the pencils")
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      opened = ctx.dir |> Path.join("opened") |> File.read!() |> Jason.decode!()
      assert opened["type"] == "open"
      assert Map.take(opened, ["door", "tools"]) == %{}
    end
  end

  describe "a session's name" do
    test "is not changed where its harness has no way to be told", ctx do
      id = start!(program(ctx, folded("s-1")), "paper", "Fold a crane")
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      row = row!(ctx, id)
      named = %{"task_id" => id, "expected_rev" => row["revision"], "title" => "The crane"}

      assert Service.call(ctx.s, request(ctx.s, "update", named)) ==
               {:error, :unsupported_operation}

      assert row!(ctx, id)["title"] == "Fold a crane"
      # What else an update changes is Code's own.
      pinned = named |> Map.delete("title") |> Map.put("pinned", true)
      assert {:ok, _} = Service.call(ctx.s, request(ctx.s, "update", pinned))
    end
  end

  describe "a session that is open in another app" do
    # The program found it so, as Codex's does.
    test "is not told to fork where its harness can make no copy", ctx do
      held = &elsewhere/3
      id = start!(planned(ctx, held), "paper", "Fold a crane")
      assert_receive {:coding_activity, _, ^id, :failed}, @turn_ms
      row = row!(ctx, id)
      assert row["restriction"] == "held_elsewhere"
      refute "fork" in row["allowed_actions"]

      closed = "This session is open in a terminal. Close it there to continue here. "
      view = view!(ctx, id)
      assert %{"failure" => "held_elsewhere", "failure_message" => ^closed <> _} = view
      asked = request(ctx.s, "details", %{"task_id" => id})

      assert {:ok, %{"turns" => [%{"failure_message" => ^closed <> _}]}} =
               Service.call(ctx.s, asked)

      fields = %{"intent" => "continue", "task_id" => id, "text" => "Go on"}
      fields = Map.put(fields, "expected_rev", row["revision"])
      refused = Service.call(ctx.s, request(ctx.s, "turn", fields))
      assert {:error, {:held_elsewhere, ^closed <> _} = why} = refused
      assert %{code: "held_elsewhere", message: ^closed <> _} = Protocol.error("r_1", why)

      other = start!(planned(ctx, held), "claude", "Fold a crane")
      assert_receive {:coding_activity, _, ^other, :failed}, @turn_ms
      assert view!(ctx, other)["failure_message"] =~ "Fork it, or close it there"

      fields =
        Map.merge(fields, %{"task_id" => other, "expected_rev" => row!(ctx, other)["revision"]})

      assert Service.call(ctx.s, request(ctx.s, "turn", fields)) == {:error, :held_elsewhere}
    end
  end

  describe "a session's recap" do
    # Its project is told how each session stands, and only one that can be asked is.
    test "is asked for only where its harness can ask a copy of it", ctx do
      :ok = CodeProjects.at(ctx.c, -ctx.c.now)
      assert :ok = Sync.keep(ctx.s)
      paper = start!(program(ctx, folded("s-1")), "paper", "Fold a crane")
      assert_receive {:coding_activity, _, ^paper, :completed}, @turn_ms
      claude = start!(planned(ctx, &spoken/3), "claude", "Ask the folder")
      assert_receive {:coding_activity, _, ^claude, :completed}, @turn_ms

      # Long after either went quiet.
      :ok = CodeProjects.at(ctx.c, 1_000_000_000)
      assert {:ok, jobs} = CodeProjects.recaps(ctx.c, {:claim, 8})
      assert Enum.map(jobs, & &1.task_id) == [claude]
      assert {:ok, _} = Sync.flush(ctx.s, server: ctx.s.repo)
      assert {:ok, %{sessions: told}} = CodeProjects.sessions(ctx.c)
      stands = for %{task_id: id, outcome: "completed", text: nil} <- told, do: id
      assert Enum.sort(stands) == Enum.sort([paper, claude])
    end
  end

  describe "a fork" do
    test "is neither offered nor taken for a harness that has no way to make one", ctx do
      ctx = planned(ctx, &spoken/3)
      id = start!(ctx, "paper", "Fold a crane")
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms

      row = row!(ctx, id)
      assert "turn" in row["allowed_actions"]
      refute "fork" in row["allowed_actions"]

      fork = %{
        "intent" => "fork",
        "task_id" => id,
        "expected_rev" => row["revision"],
        "text" => "Fold it another way"
      }

      assert Service.call(ctx.s, request(ctx.s, "turn", fork)) ==
               {:error, :unsupported_operation}
    end

    test "is made by a harness that has one", ctx do
      script = """
      #{hear("opened")}
      #{print(%{did: "sit", desk: "d-1"})}
      #{hear("heard")}
      #{print(%{did: "done"})}
      """

      id = start!(program(ctx, script), "pencil", "Draw a crane")
      assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
      row = row!(ctx, id)
      assert "fork" in row["allowed_actions"]

      ctx = program(ctx, String.replace(script, "d-1", "d-2"))
      fork = on_row(ctx, row, "fork", "Draw it another way")

      assert {:ok, %{"task_id" => copy}} = Service.call(ctx.s, request(ctx.s, "turn", fork))
      assert_receive {:coding_activity, _, ^copy, :completed}, @turn_ms
      assert copy != id
      assert [%{"with" => first}, %{"with" => second}] = said(ctx, "opened")
      assert {first["fork_of"], second["fork_of"]} == {nil, "d-1"}
    end
  end

  # --- the computer -----------------------------------------------------------

  # A program that speaks the worker's own events, so that no driver stands between: what
  # it was opened with is in `opened`. A `call` waits for its answer.
  defp spoken(task, _request, _opts, call \\ nil) do
    script = """
    #{hear("opened")}
    #{print(%{type: "bound", native_id: "p-1"})}
    #{hear("heard")}
    #{if call, do: call <> "\n" <> hear("heard")}
    #{print(%{type: "result", outcome: "completed"})}
    """

    program = %{program: "/bin/sh", argv: ["-c", script], env: %{}, cwd: task.cwd}
    {:ok, Map.merge(program, %{launch: CodingDriver.stays_up(), session_tools: true})}
  end

  # One that finds its session open in another app, and has no driver either.
  defp elsewhere(task, _request, _opts) do
    script = """
    #{hear("opened")}
    #{print(%{type: "bound", native_id: "p-1"})}
    #{hear("heard")}
    #{print(%{type: "error", code: "held_elsewhere"})}
    """

    program = %{program: "/bin/sh", argv: ["-c", script], env: %{}, cwd: task.cwd}
    {:ok, Map.put(program, :launch, CodingDriver.stays_up())}
  end

  # `script` is the harness's program: it is asked its version, its account and its menus,
  # and its own plan starts it.
  defp program(ctx, script, more \\ []),
    do: %{ctx | s: ThirdHarness.computer(ctx.s, ctx.home, script, more)}

  # A program in place of the harness's, whose plan `prepare` is.
  defp planned(ctx, prepare),
    do: %{ctx | s: %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, prepare)}}

  # `scope` where `happens` is what comes to pass once a turn is planned, before its launch.
  defp before_launch(scope, happens) do
    prepare = fn task, request, _opts ->
      {:ok, plan, _host, _login} =
        if request["type"] == "session_message",
          do: Options.keep(task, scope),
          else: Options.prepare(task, request, scope)

      happens.()
      {:ok, plan}
    end

    %{scope | opts: Keyword.put(scope.opts, :prepare, prepare)}
  end

  # Each word the program was started with ends with a NUL, and each start with one more.
  defp command, do: ~S(printf '%s\0' "$@" >> command; printf '\0' >> command)

  defp commands(ctx) do
    case File.read(Path.join(ctx.dir, "command")) do
      {:ok, text} -> text |> String.split("\0\0", trim: true) |> Enum.map(&String.split(&1, "\0"))
      {:error, :enoent} -> []
    end
  end

  defp hear(file), do: ~s(IFS= read -r line; printf '%s\\n' "$line" >> #{file})

  defp print(event) do
    text = event |> Jason.encode!() |> String.replace("'", ~S('\''))
    "printf '%s\\n' '#{text}'"
  end

  defp sheet(id) do
    Enum.map_join(
      [%{type: "sheet", id: id, by: "folder-2"}, %{type: "folding", turn: "f-1"}],
      "\n",
      &print/1
    )
  end

  defp folded(id), do: Enum.join([command(), sheet(id), print(%{type: "folded"})], "\n")

  defp said(ctx, file) do
    lines = ctx.dir |> Path.join(file) |> File.read!() |> String.split("\n", trim: true)
    Enum.map(lines, &Jason.decode!/1)
  end

  defp gate(ctx, name) do
    path = Path.join(ctx.dir, name)
    {_, 0} = System.cmd("mkfifo", [path])
    path
  end

  # --- the app ------------------------------------------------------------------

  defp started(ctx, agent, text) do
    fields = %{"intent" => "start", "agent" => agent, "folder_id" => ctx.folder}
    Map.merge(fields, %{"expected_rev" => 0, "text" => text})
  end

  defp start!(ctx, agent, text) do
    turn = request(ctx.s, "turn", chosen(ctx, started(ctx, agent, text)))
    assert {:ok, %{"task_id" => id}} = Service.call(ctx.s, turn)
    id
  end

  # An app shows the menus of a folder, or of a session's row, before a Send and says which
  # ones it was made from. A program that stands in for a plan of the harness's own has none.
  defp chosen(ctx, fields), do: chosen(ctx, fields, fields)

  defp chosen(%{s: %{opts: opts} = s}, fields, place) do
    if opts[:check],
      do: fields,
      else: ThirdHarness.chosen(fields, ThirdHarness.options!(s, place))
  end

  # The revision of menus that have nothing to choose, for a draft or a session's row.
  defp unchosen!(ctx, place) do
    menus = ThirdHarness.options!(ctx.s, place)
    assert %{"permission_fields" => [], "permissions" => [], "models" => []} = menus
    assert %{"selected_permission_id" => nil, "policy_revision" => revision} = menus
    revision
  end

  # A session of Paper's, and one of Claude Code's that wrote `text` to it.
  defp written(ctx, text) do
    id = start!(program(ctx, folded("s-1")), "paper", "Fold a crane")
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    ask = %{session: id, message: text, reply: false}
    call = print(%{type: "tool_call", ref: "c1", name: "message_session", arguments: ask})
    other = start!(planned(ctx, &spoken(&1, &2, &3, call)), "claude", "Ask the folder")
    assert_receive {:coding_activity, _, ^other, :completed}, @turn_ms
    assert due(ctx) == [id]
    {id, other}
  end

  # The sessions a message waits for once `id` has run again: one that its turn never read
  # waits for that before it goes a second time.
  defp left(ctx, id) do
    continue!(program(ctx, folded("s-1")), id, "Go on")
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    due(ctx)
  end

  defp due(ctx) do
    assert {:ok, ids} = MachineStore.operation({:message, :due}, server: ctx.store)
    ids
  end

  # A build of the specification `name` of the folder, which its owner approves.
  defp built(ctx, name) do
    place = %{"folder_id" => ctx.folder}
    assert {:ok, %{"projects" => [project]}} = Service.call(ctx.s, request(ctx.s, "projects"))
    assert {:ok, %{"files" => files}} = Service.call(ctx.s, request(ctx.s, "spec_files", place))
    file = Enum.find(files, &(&1["name"] == name))
    of = %{"project_id" => project["project_id"], "project_revision" => project["revision"]}
    sha = Files.sha256(File.read!(Path.join(ctx.dir, name)))
    approved = %{"file_id" => file["file_id"], "sha256" => sha, "expected_rev" => 2}
    approve = place |> Map.merge(of) |> Map.merge(approved)
    assert {:ok, spec} = Service.call(ctx.s, request(ctx.s, "approve_spec", approve))
    spec = Map.take(spec, ~w(spec_id spec_digest source_revision))
    turn = %{started(ctx, "paper", "Fold the plan") | "intent" => "build"}
    chosen(ctx, turn |> Map.merge(of) |> Map.merge(spec))
  end

  defp continue!(ctx, id, text) do
    fields = on_row(ctx, row!(ctx, id), "continue", text)
    assert {:ok, %{"task_id" => ^id}} = Service.call(ctx.s, request(ctx.s, "turn", fields))
  end

  # A Send to the session a row shows.
  defp on_row(ctx, %{"task_id" => id, "revision" => rev} = row, intent, text) do
    fields = %{"intent" => intent, "task_id" => id, "expected_rev" => rev, "text" => text}
    chosen(ctx, fields, row)
  end

  # The process that owns the session's turn, or its program between two.
  defp owner!(%{s: s}, id) do
    at = {s.home, s.executor_id, s.owner, id}
    assert [{owner, _}] = Registry.lookup(s.opts[:active], at)
    owner
  end

  defp row!(ctx, id) do
    assert {:ok, %{"rows" => rows}} = Service.call(ctx.s, request(ctx.s, "list"))
    assert %{} = Enum.find(rows, &(&1["task_id"] == id))
  end

  defp view!(ctx, id) do
    assert {:ok, view} = Service.call(ctx.s, request(ctx.s, "open", %{"task_id" => id}))
    view
  end

  # What the turn shows once it holds what `seen?` looks for.
  defp live!(ctx, id, seen?) do
    ask = request(ctx.s, "live", %{"task_id" => id, "after_seq" => 0})
    assert {:ok, %{"items" => items}} = Service.call(ctx.s, ask)

    if seen?.(items) do
      items
    else
      assert_receive {:coding_progress, _, ^id, _}, @turn_ms
      live!(ctx, id, seen?)
    end
  end
end
