defmodule FermixCore.Coding.SessionExchangeTest do
  @moduledoc """
  Two sessions of one computer write to each other through the real store, the
  real worker, the real live owner and the real delivery. Each CLI is a script
  that speaks the worker's own events, so it calls a tool as Claude Code's
  driver relays one.
  """
  use ExUnit.Case, async: true

  alias FermixCoding.SessionMessage
  alias FermixCoding.Wire
  alias FermixCore.Coding.Executor.Delivery
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.SessionDoor
  alias FermixCore.Coding.Executor.Shown
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.TelemetryCapture
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]

  # A turn starts its own process and reads its folder: a busy machine takes
  # seconds for each.
  @turn_ms 20_000

  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup ctx do
    test = self()
    root = SafeRm.make_tmp_dir!("code-exchange")
    on_exit(fn -> SafeRm.rm_rf!(root) end)

    for name <- ~w(orchard harbour reeds),
        do: File.mkdir_p!(Path.join([root, "code", name, ".git"]))

    private = Path.join(root, "private")
    File.mkdir_p!(private)
    store = CodingStore.start!()
    path = Path.join(private, "home.db")
    child = {Repo, name: nil, enabled: true, coding_store: store, database_path: path}
    repo = start_supervised!(child)
    scripts = start_supervised!({Agent, fn -> %{} end})
    runtime = CodingDriver.options(worker: ctx.worker)
    check = fn v, _ -> %{vendor: v, account_id: "userA", ready: true, state: :ready} end

    index =
      start_supervised!(
        {Index,
         name: nil,
         store: store,
         repo: repo,
         registry: runtime[:registry],
         watch: fn _ -> {:ok, []} end,
         profile_mark: fn _ -> :fixture end,
         scan: fn _, _, _ -> {:ok, %{changed: 0, cursor: nil}} end,
         enabled?: fn -> true end}
      )

    opts =
      Keyword.merge(runtime,
        repo: repo,
        store: store,
        index: index,
        epoch: 1,
        # Room for both sessions at once.
        total_memory_bytes: 64 * 1024 ** 3,
        check: check,
        passive: check,
        prepare: &prepare({test, scripts}, &1, &2, &3),
        computer_name: "Lab",
        always_on?: false,
        enabled?: fn -> true end,
        computers: fn -> {:ok, []} end,
        os_home: Path.join(root, "code"),
        home: private,
        protected: []
      )

    who = %{device: "phone", client: :phone, role: :primary, owner: "main", caller: :independent}
    {:ok, s, _} = Service.open(who, opts)
    {:ok, _} = Service.call(s, request(s, "continue", %{"expected_rev" => 0}))
    {:ok, _} = Registry.register(opts[:registry], {:index, s.home, s.owner}, :phone)
    %{s: s, opts: opts, store: store, root: root, scripts: scripts}
  end

  # The CLI of a folder's next turn is the next script the test gave it.
  defp prepare({test, scripts}, task, _request, opts) do
    name = Path.basename(task.cwd)

    case Agent.get_and_update(scripts, &Map.pop_lazy(&1, name, fn -> [] end)) do
      [] ->
        {:error, :cli_unavailable}

      [{:refuse, reason} | rest] ->
        :ok = Agent.update(scripts, &Map.put(&1, name, rest))
        send(test, {:refused, reason})
        {:error, reason}

      [script | rest] ->
        :ok = Agent.update(scripts, &Map.put(&1, name, rest))
        env = %{"LANG" => "C", "PATH" => "/usr/bin:/bin"}
        program = %{program: "/bin/sh", argv: ["-c", script], env: env, cwd: task.cwd}
        tools = task.agent == "claude" or SessionDoor.open(opts)
        program = Map.put(program, :launch, CodingDriver.stays_up())
        {:ok, Map.merge(program, %{steer: true, interrupt: true, session_tools: tools})}
    end
  end

  defp next_turn(ctx, name, steps) do
    script = if is_list(steps), do: script(name, steps), else: steps
    Agent.update(ctx.scripts, &Map.update(&1, name, [script], fn given -> given ++ [script] end))
  end

  # A CLI that opens its session, reads its prompt into `prompts` of its
  # folder, names its native turn and goes on with `steps`.
  defp script(name, steps) do
    opening = [
      {:hear, "opens"},
      {:say, %{type: "bound", native_id: "native-#{name}"}},
      {:hear, "prompts"},
      {:say, %{type: "started", native_turn: "t#{System.unique_integer([:positive])}"}}
    ]

    Enum.join(["set -eu" | Enum.map(opening ++ steps, &step/1)], "\n")
  end

  defp step({:say, event}), do: "printf '%s\\n' " <> quoted(Jason.encode!(event))
  defp step({:hear, file}), do: ~s(IFS= read -r line; printf '%s\\n' "$line" >> #{file})
  defp step({:gate, name}), do: "IFS= read -r passed < #{name}"

  # A steer is heard into `steers`, and what is said of it names it by its ref,
  # which the script keeps as `name`.
  defp step({:steer, name}) do
    ref = ~S(${line#*'"ref":"'})
    step({:hear, "steers"}) <> "; #{name}=#{ref}; #{name}=${#{name}%%'\"'*}"
  end

  defp step({said, name}) when said in [:queued, :accepted, :refused] do
    event =
      case said do
        :queued -> Wire.queued("steer", "REF")
        :accepted -> Wire.acceptance("steer", "REF")
        :refused -> Wire.rejection("steer", "REF")
      end

    String.replace(step({:say, event}), "REF", ~s('"$#{name}"'))
  end

  defp quoted(text), do: "'" <> String.replace(text, "'", ~S('\'')) <> "'"

  defp calls(name, arguments) do
    call = %{type: "tool_call", ref: "c1", name: name, arguments: arguments}
    [{:say, call}, {:hear, "answers"}]
  end

  defp sends(to, message, reply \\ true),
    do: calls("message_session", %{session: to, message: message, reply: reply})

  defp says(text), do: [{:say, %{type: "item", kind: "reply", phase: "final", text: text}}]

  defp ends(text \\ "Done."),
    do: says(text) ++ [{:say, %{type: "result", outcome: "completed"}}]

  defp heard(ctx, name, file) do
    [ctx.root, "code", name, file]
    |> Path.join()
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  # The owner approves the folder, or takes that back.
  defp approval(ctx, name, op) do
    {:ok, %{"folders" => folders}} = Service.call(ctx.s, request(ctx.s, "folders"))
    %{"folder_id" => folder, "revision" => rev} = Enum.find(folders, &(&1["name"] == name))
    asked = request(ctx.s, op, %{"folder_id" => folder, "expected_rev" => rev})
    {:ok, _} = Service.call(ctx.s, asked)
    folder
  end

  # A session of the folder, whose first turn has ended.
  defp session(ctx, name, agent \\ "codex") do
    folder = approval(ctx, name, "grant")
    next_turn(ctx, name, ends())

    turn = %{
      "text" => "Look at the #{name}",
      "intent" => "start",
      "agent" => agent,
      "folder_id" => folder,
      "expected_rev" => 0
    }

    {:ok, %{"task_id" => id}} = Service.call(ctx.s, request(ctx.s, "turn", turn))
    assert_receive {:coding_activity, _, ^id, :completed}, @turn_ms
    id
  end

  defp continue(ctx, id, text \\ "Go on") do
    attrs = %{"text" => text, "intent" => "continue", "task_id" => id}
    attrs = Map.put(attrs, "expected_rev", row(ctx, id)["revision"])
    assert {:ok, receipt} = Service.call(ctx.s, request(ctx.s, "turn", attrs))
    receipt
  end

  # A turn of the session that is under way.
  defp working(ctx, id) do
    receipt = continue(ctx, id, "Keep at it")
    live(ctx, id, &(&1 != []))
    receipt
  end

  defp of_turn(receipt, more),
    do:
      Map.merge(
        Map.take(receipt, ~w(task_id turn_id)),
        Map.put(more, "expected_rev", receipt["revision"])
      )

  # The session's live view once it holds what `seen?` looks for.
  defp live(ctx, id, seen?) do
    ask = request(ctx.s, "live", %{"task_id" => id, "after_seq" => 0})
    {:ok, %{"items" => items}} = Service.call(ctx.s, ask)

    if seen?.(items) do
      items
    else
      assert_receive {:coding_progress, _, ^id, _}, @turn_ms
      live(ctx, id, seen?)
    end
  end

  defp gate(ctx, name, file) do
    path = Path.join([ctx.root, "code", name, file])
    {_, 0} = System.cmd("mkfifo", [path])
    path
  end

  defp row(ctx, id) do
    {:ok, view} = Service.call(ctx.s, request(ctx.s, "open", %{"task_id" => id}))
    view
  end

  defp listed(ctx, id) do
    {:ok, %{"rows" => rows}} = Service.call(ctx.s, request(ctx.s, "list"))
    Enum.find(rows, &(&1["task_id"] == id))
  end

  defp delivering(ctx, opts \\ []) do
    start_supervised!({Delivery, Keyword.merge([name: nil] ++ ctx.opts, opts)})
  end

  # The words of each message a session's CLI was given, in order: the owner's
  # as they are, another session's with who sent it.
  defp given(ctx, name, file) do
    for %{"text" => text} <- heard(ctx, name, file) do
      case SessionMessage.read(text) do
        {:ok, %{from: from, text: words}} -> {from.kind, words}
        :error -> text
      end
    end
  end

  defp next(ctx, id) do
    {:ok, found} = MachineStore.operation({:message, {:next, id}}, server: ctx.store)
    found
  end

  test "a message starts the other session, whose answer starts the first one again", ctx do
    apples = session(ctx, "orchard")
    boats = session(ctx, "harbour")
    delivering(ctx)
    next_turn(ctx, "orchard", sends("Look at the harbour", "Is the hull done?") ++ ends("Asked."))
    next_turn(ctx, "harbour", ends("The hull is done."))
    next_turn(ctx, "orchard", ends("Then I go on."))
    continue(ctx, apples)
    assert_receive {:coding_activity, _, ^apples, :completed}, @turn_ms
    assert_receive {:coding_activity, _, ^boats, :completed}, @turn_ms
    assert_receive {:coding_activity, _, ^apples, :completed}, @turn_ms

    assert [%{"type" => "tool_answer", "ref" => "c1", "error" => false, "text" => sent}] =
             heard(ctx, "orchard", "answers")

    assert sent =~ boats

    assert %{"text" => asked} = List.last(heard(ctx, "harbour", "prompts"))
    # A turn it starts has no one else's work to end on, so its last words answer.
    assert asked =~ "Your final answer of this turn goes back to that session"
    assert {:ok, %{from: from, text: "Is the hull done?"}} = SessionMessage.read(asked)
    assert %{task_id: ^apples, title: "Look at the orchard", agent: "codex"} = from
    assert from.kind == "message"

    assert %{"text" => answered} = List.last(heard(ctx, "orchard", "prompts"))
    assert {:ok, %{from: from, text: "The hull is done."}} = SessionMessage.read(answered)
    assert %{task_id: ^boats, kind: "answer"} = from
    assert next(ctx, apples) == nil and next(ctx, boats) == nil

    # The person hears of a turn a message started as of any other: beside the
    # first turn of each session, the one that asked and the two after it.
    {:ok, %{"entries" => entries}} = Service.call(ctx.s, request(ctx.s, "inbox"))
    assert Map.new(entries, &{&1["task_id"], &1["unread"]}) == %{apples => 3, boats => 2}
  end

  describe "a message to a session at work" do
    setup ctx do
      apples = session(ctx, "orchard")
      boats = session(ctx, "harbour")
      delivering(ctx)
      %{apples: apples, boats: boats}
    end

    test "goes into its turn, shows whose it is, and is sent once", ctx do
      %{apples: apples, boats: boats} = ctx
      [read, over] = for name <- ~w(read over), do: gate(ctx, "harbour", name)

      next_turn(
        ctx,
        "harbour",
        [{:steer, "one"}, {:queued, "one"}, {:gate, "read"}, {:accepted, "one"}] ++
          [{:gate, "over"} | ends("The hull is done.")]
      )

      next_turn(ctx, "orchard", sends("Look at the harbour", "Is the hull done?") ++ ends())
      next_turn(ctx, "orchard", ends("Then I go on."))
      working(ctx, boats)
      continue(ctx, apples)
      assert_receive {:coding_activity, _, ^apples, :completed}, @turn_ms
      waits = [%{"task_id" => boats, "title" => "Look at the harbour"}]
      assert %{"activity" => "idle", "waiting_for" => ^waits} = row(ctx, apples)
      assert %{"waiting_for" => ^waits} = listed(ctx, apples)
      # Its CLI holds the message, which its agent has yet to read.
      assert [%{"text" => "Keep at it"}] = live(ctx, boats, &(&1 != []))
      CodingDriver.open_gate(read)
      phone = live(ctx, boats, &Enum.any?(&1, fn item -> item["from"] end))
      for items <- [phone, on_the_desktop(ctx, boats)], do: shown(items, apples)
      CodingDriver.open_gate(over)
      assert_receive {:coding_activity, _, ^boats, :completed}, @turn_ms
      assert_receive {:coding_activity, _, ^apples, :completed}, @turn_ms

      assert given(ctx, "harbour", "steers") == [{"message", "Is the hull done?"}]
      assert given(ctx, "harbour", "prompts") == ["Look at the harbour", "Keep at it"]
      assert List.last(given(ctx, "orchard", "prompts")) == {"answer", "The hull is done."}
      refute Map.has_key?(listed(ctx, apples), "waiting_for")
    end

    defp shown(items, sender) do
      assert [%{"text" => "Keep at it"} = asked, %{"text" => "Is the hull done?"} = sent] = items
      refute Map.has_key?(asked, "from")

      assert sent["from"] == %{
               "task_id" => sender,
               "title" => "Look at the orchard",
               "agent" => "codex",
               "kind" => "message",
               "project" => "orchard"
             }
    end

    defp on_the_desktop(ctx, id) do
      who = %{device: "mac", client: :desktop, role: :primary, owner: "main"}
      {:ok, s, _} = Service.open(Map.put(who, :caller, :independent), ctx.opts)
      {:ok, _} = Service.call(s, request(s, "continue", %{"expected_rev" => 0}))
      ask = request(s, "live", %{"task_id" => id, "after_seq" => 0})
      {:ok, %{"items" => items}} = Service.call(s, ask)
      items
    end

    test "is answered with the tool, and the turn's last words stay its owner's", ctx do
      %{apples: apples, boats: boats} = ctx

      next_turn(
        ctx,
        "harbour",
        [{:steer, "one"}, {:accepted, "one"}] ++
          sends(apples, "The hull is done.", false) ++ ends("I painted on.")
      )

      next_turn(ctx, "orchard", sends("Look at the harbour", "Is the hull done?") ++ ends())
      next_turn(ctx, "orchard", ends("Then I go on."))
      working(ctx, boats)
      continue(ctx, apples)

      for id <- [apples, boats, apples],
          do: assert_receive({:coding_activity, _, ^id, :completed}, @turn_ms)

      assert [%{"text" => came}] = heard(ctx, "harbour", "steers")
      assert came =~ "message_session tool to session #{apples}, with reply false"
      assert [%{"error" => false, "text" => sent}] = heard(ctx, "harbour", "answers")
      assert sent =~ "as the answer"

      assert [_, _, {"answer", "The hull is done."}] = given(ctx, "orchard", "prompts")
      assert next(ctx, apples) == nil and next(ctx, boats) == nil
      refute Map.has_key?(listed(ctx, apples), "waiting_for")
    end

    test "left unread as the turn ends is the first of its next turn", ctx do
      %{apples: apples, boats: boats} = ctx
      held = [{:steer, "one"}, {:queued, "one"}]
      next_turn(ctx, "harbour", held ++ ends("Kept at it."))
      next_turn(ctx, "harbour", ends("The hull is done."))
      next_turn(ctx, "orchard", sends("Look at the harbour", "Is the hull done?") ++ ends())
      next_turn(ctx, "orchard", ends("Then I go on."))
      working(ctx, boats)
      continue(ctx, apples)

      for id <- [apples, boats, boats, apples],
          do: assert_receive({:coding_activity, _, ^id, :completed}, @turn_ms)

      assert List.last(given(ctx, "harbour", "prompts")) == {"message", "Is the hull done?"}
      assert List.last(given(ctx, "orchard", "prompts")) == {"answer", "The hull is done."}
    end

    test "that its CLI refuses waits for its next turn, and its sender hears of no error", ctx do
      %{apples: apples, boats: boats} = ctx
      asked = gate(ctx, "harbour", "asked")
      refused = [{:steer, "one"}, {:refused, "one"}, {:gate, "asked"}]
      next_turn(ctx, "harbour", refused ++ ends("Kept at it."))
      next_turn(ctx, "harbour", ends("The hull is done."))
      next_turn(ctx, "orchard", sends("Look at the harbour", "Is the hull done?") ++ ends())
      next_turn(ctx, "orchard", ends("Then I go on."))
      working(ctx, boats)
      TelemetryCapture.attach([[:fermix, :code, :message]], from_task: apples, state: "waiting")
      continue(ctx, apples)
      assert_receive {:coding_activity, _, ^apples, :completed}, @turn_ms
      # Written, then handed over and refused, while that turn still runs.
      for _step <- 1..2, do: assert_receive({:telemetry, _, _, %{to_task: ^boats}}, @turn_ms)
      CodingDriver.open_gate(asked)

      for id <- [boats, boats, apples],
          do: assert_receive({:coding_activity, _, ^id, :completed}, @turn_ms)

      assert List.last(given(ctx, "harbour", "prompts")) == {"message", "Is the hull done?"}
      assert List.last(given(ctx, "orchard", "prompts")) == {"answer", "The hull is done."}
    end

    # Claude Code runs a steer it had not read as its turn ended as a further
    # turn, whose reply is the message's answer. The one before was for the owner.
    test "read only after the turn's own work is answered by what came after", ctx do
      %{apples: apples, boats: boats} = ctx

      next_turn(
        ctx,
        "harbour",
        [{:steer, "one"}, {:queued, "one"}] ++
          says("Kept at it.") ++
          [{:accepted, "one"}, {:say, %{type: "started", native_turn: "later"}}] ++
          ends("The hull is done.")
      )

      next_turn(ctx, "orchard", sends("Look at the harbour", "Is the hull done?") ++ ends())
      next_turn(ctx, "orchard", ends("Then I go on."))
      working(ctx, boats)
      continue(ctx, apples)

      for id <- [apples, boats, apples],
          do: assert_receive({:coding_activity, _, ^id, :completed}, @turn_ms)

      assert List.last(given(ctx, "orchard", "prompts")) == {"answer", "The hull is done."}
    end
  end

  describe "a message that cannot reach its session" do
    setup ctx do
      TelemetryCapture.attach([[:fermix, :code, :message]], agent: "code")
      %{apples: session(ctx, "orchard"), boats: session(ctx, "harbour")}
    end

    test "goes back to its sender with the reason once waiting would not help", ctx do
      %{apples: apples, boats: boats} = ctx
      delivering(ctx)
      next_turn(ctx, "harbour", {:refuse, :signed_out})
      next_turn(ctx, "orchard", sends("Look at the harbour", "Is the hull done?") ++ ends())
      next_turn(ctx, "orchard", ends("I tell the person."))
      continue(ctx, apples)
      for _turn <- 1..2, do: assert_receive({:coding_activity, _, ^apples, :completed}, @turn_ms)
      assert {"notice", why} = List.last(given(ctx, "orchard", "prompts"))
      assert why =~ "was not read" and why =~ "Sign in to the coding CLI"
      assert next(ctx, boats) == nil
    end

    # What it asked for was worked for, and only the person can clear its way.
    test "waits as an answer whatever stands in its way, until its session can take it", ctx do
      %{apples: apples, boats: boats} = ctx
      next_turn(ctx, "harbour", ends("The hull is done."))
      next_turn(ctx, "orchard", sends("Look at the harbour", "Is the hull done?") ++ ends())
      # Whatever tries come after this one find no CLI there at all.
      next_turn(ctx, "orchard", {:refuse, :signed_out})
      delivery = delivering(ctx, every_ms: 60_000_000)
      continue(ctx, apples)

      for id <- [apples, boats],
          do: assert_receive({:coding_activity, _, ^id, :completed}, @turn_ms)

      assert_receive {:refused, :signed_out}, @turn_ms
      looks(delivery, :held)
      assert %{kind: "answer", text: "The hull is done.", standing: :idle} = next(ctx, apples)

      next_turn(ctx, "orchard", ends("Then I go on."))
      send(delivery, :look)
      assert_receive {:coding_activity, _, ^apples, :completed}, @turn_ms
      assert List.last(given(ctx, "orchard", "prompts")) == {"answer", "The hull is done."}
    end

    test "goes back from behind an answer that only the person can let through", ctx do
      %{apples: apples, boats: boats} = ctx
      next_turn(ctx, "harbour", ends("The hull is done."))
      next_turn(ctx, "harbour", sends("Look at the orchard", "Mind the rope.", false) ++ ends())
      next_turn(ctx, "harbour", ends("I tell the person."))
      next_turn(ctx, "orchard", sends("Look at the harbour", "Is the hull done?") ++ ends())
      # The orchard's next turn finds no CLI, however often it is tried.
      delivery = delivering(ctx, every_ms: 60_000_000)
      continue(ctx, apples)

      for id <- [apples, boats],
          do: assert_receive({:coding_activity, _, ^id, :completed}, @turn_ms)

      looks(delivery, :held)
      continue(ctx, boats, "Tell the orchard")
      for _turn <- 1..2, do: assert_receive({:coding_activity, _, ^boats, :completed}, @turn_ms)
      assert {"notice", why} = List.last(given(ctx, "harbour", "prompts"))
      assert why =~ "was not read"
      assert %{kind: "answer", text: "The hull is done."} = next(ctx, apples)
      looks(delivery, :held)
    end

    # Its CLI ends at once, and would for another turn on the same words. The
    # owner's own next one brings the answer.
    test "is an answer whose turn failed, and comes inside the next one that runs", ctx do
      %{apples: apples, boats: boats} = ctx
      next_turn(ctx, "harbour", ends("The hull is done."))
      next_turn(ctx, "orchard", sends("Look at the harbour", "Is the hull done?") ++ ends())
      for _turn <- 1..2, do: next_turn(ctx, "orchard", "exit 3")
      next_turn(ctx, "orchard", [{:steer, "one"}, {:accepted, "one"}] ++ ends("Then I go on."))
      delivery = delivering(ctx, every_ms: 60_000_000)
      continue(ctx, apples)

      for id <- [apples, boats],
          do: assert_receive({:coding_activity, _, ^id, :completed}, @turn_ms)

      assert_receive {:coding_activity, _, ^apples, :failed}, @turn_ms
      idle(delivery)
      continue(ctx, apples)
      assert_receive {:coding_activity, _, ^apples, :failed}, @turn_ms
      idle(delivery)
      continue(ctx, apples, "Now go on")
      assert_receive {:coding_activity, _, ^apples, :completed}, @turn_ms
      assert List.last(given(ctx, "orchard", "prompts")) == "Now go on"
      assert given(ctx, "orchard", "steers") == [{"answer", "The hull is done."}]
    end

    test "is an answer to a folder approved no more, and goes as it is approved", ctx do
      %{apples: apples, boats: boats} = ctx
      asked = gate(ctx, "harbour", "asked")
      next_turn(ctx, "harbour", [{:gate, "asked"}] ++ ends("The hull is done."))
      next_turn(ctx, "orchard", sends("Look at the harbour", "Is the hull done?") ++ ends())
      next_turn(ctx, "orchard", ends("Then I go on."))
      delivery = delivering(ctx, every_ms: 60_000_000)
      continue(ctx, apples)
      assert_receive {:coding_activity, _, ^apples, :completed}, @turn_ms
      approval(ctx, "orchard", "ungrant")
      CodingDriver.open_gate(asked)
      assert_receive {:coding_activity, _, ^boats, :completed}, @turn_ms
      looks(delivery, :held)
      approval(ctx, "orchard", "grant")
      assert_receive {:coding_activity, _, ^apples, :completed}, @turn_ms
      assert List.last(given(ctx, "orchard", "prompts")) == {"answer", "The hull is done."}
    end

    test "ends at once as the owner archives its session", ctx do
      %{apples: apples, boats: boats} = ctx
      next_turn(ctx, "harbour", ends("The hull is done."))
      next_turn(ctx, "orchard", sends("Look at the harbour", "Is the hull done?") ++ ends())
      next_turn(ctx, "orchard", "exit 3")
      delivery = delivering(ctx, every_ms: 60_000_000)
      continue(ctx, apples)

      for id <- [apples, boats],
          do: assert_receive({:coding_activity, _, ^id, :completed}, @turn_ms)

      assert_receive {:coding_activity, _, ^apples, :failed}, @turn_ms
      idle(delivery)
      filed = %{"task_id" => apples, "expected_rev" => row(ctx, apples)["revision"]}
      {:ok, _} = Service.call(ctx.s, request(ctx.s, "update", Map.put(filed, "archived", true)))

      assert_receive {:telemetry, _, _, %{to_task: ^apples, kind: "answer", state: "returned"}},
                     @turn_ms
    end

    test "is told of at once as the owner forgets its session", ctx do
      %{apples: apples, boats: boats} = ctx
      next_turn(ctx, "orchard", sends("Look at the harbour", "Is the hull done?") ++ ends())
      next_turn(ctx, "orchard", ends("I tell the person."))
      # However often it is tried before the owner forgets it.
      for _try <- 1..10, do: next_turn(ctx, "harbour", {:refuse, :code_capacity_full})
      delivery = delivering(ctx, every_ms: 60_000_000)
      continue(ctx, apples)
      assert_receive {:coding_activity, _, ^apples, :completed}, @turn_ms
      looks(delivery, :waits)
      forget = %{"task_id" => boats, "expected_rev" => row(ctx, boats)["revision"]}
      {:ok, _} = Service.call(ctx.s, request(ctx.s, "forget", forget))
      assert_receive {:coding_activity, _, ^apples, :completed}, @turn_ms
      assert {"notice", why} = List.last(given(ctx, "orchard", "prompts"))
      assert why =~ "was forgotten on this computer"
    end

    test "waits while what stands in its way can pass", ctx do
      %{apples: apples, boats: boats} = ctx
      next_turn(ctx, "orchard", sends("Look at the harbour", "Is the hull done?") ++ ends())
      continue(ctx, apples)
      assert_receive {:coding_activity, _, ^apples, :completed}, @turn_ms
      next_turn(ctx, "harbour", {:refuse, :code_capacity_full})
      next_turn(ctx, "harbour", ends("The hull is done."))
      next_turn(ctx, "orchard", ends("Then I go on."))
      delivery = delivering(ctx, every_ms: 60_000_000)
      assert_receive {:refused, :code_capacity_full}, @turn_ms

      # Nothing tells it when that passes, so it looks again by itself.
      %{timer: token} = :sys.get_state(delivery)
      assert is_reference(token)
      send(delivery, {:tick, token})
      assert_receive {:coding_activity, _, ^boats, :completed}, @turn_ms
      assert_receive {:coding_activity, _, ^apples, :completed}, @turn_ms
      assert List.last(given(ctx, "orchard", "prompts")) == {"answer", "The hull is done."}
    end

    # A terminal opens the session once the message is sent. Its closing is told
    # to the delivery, which waits for no tick.
    test "waits while a terminal has its Claude session open, and goes as that closes it", ctx do
      %{apples: apples} = ctx
      reeds = session(ctx, "reeds", "claude")
      next_turn(ctx, "orchard", sends("Look at the reeds", "Are they cut?") ++ ends())
      continue(ctx, apples)
      assert_receive {:coding_activity, _, ^apples, :completed}, @turn_ms
      terminal(ctx, %{"native-reeds" => :quiet})
      assert %{"restriction" => "held_elsewhere", "holder" => "external"} = row(ctx, reeds)

      delivery = delivering(ctx, every_ms: 60_000_000)
      looks(delivery, :waits)
      assert %{standing: {:waits, _}, text: "Are they cut?"} = next(ctx, reeds)
      assert given(ctx, "reeds", "prompts") == ["Look at the reeds"]

      next_turn(ctx, "reeds", ends("They are cut."))
      next_turn(ctx, "orchard", ends("Then I go on."))
      terminal(ctx, %{})
      assert_receive {:coding_activity, _, ^reeds, :completed}, @turn_ms
      assert_receive {:coding_activity, _, ^apples, :completed}, @turn_ms
      assert List.last(given(ctx, "orchard", "prompts")) == {"answer", "They are cut."}
    end

    test "is not delivered once the access it was sent under is gone", ctx do
      %{apples: apples, boats: boats} = ctx
      next_turn(ctx, "orchard", sends("Look at the harbour", "Is the hull done?") ++ ends())
      continue(ctx, apples)
      assert_receive {:coding_activity, _, ^apples, :completed}, @turn_ms
      %{message_id: id} = next(ctx, boats)
      delivering(ctx, enabled?: fn -> false end)

      assert_receive {:telemetry, _, _, %{message_id: ^id, state: "returned"}}, @turn_ms
      assert next(ctx, boats) == nil and next(ctx, apples) == nil
      assert given(ctx, "harbour", "prompts") == ["Look at the harbour"]
    end
  end

  describe "the owner's steer to an agent that reads it later" do
    setup ctx do
      delivering(ctx)
      %{boats: session(ctx, "harbour")}
    end

    test "is answered as held, and shows once the agent reads it", ctx do
      [read, over] = for name <- ~w(read over), do: gate(ctx, "harbour", name)
      held = [{:steer, "one"}, {:queued, "one"}, {:gate, "read"}]
      accepted = [{:accepted, "one"}, {:gate, "over"}]
      next_turn(ctx, "harbour", held ++ accepted ++ ends())
      receipt = working(ctx, ctx.boats)
      steer = of_turn(receipt, %{"text" => "Mind the paint"})

      assert {:ok, %{"accepted" => true, "queued" => true}} =
               Service.call(ctx.s, request(ctx.s, "steer", steer))

      assert [%{"text" => "Keep at it"}] = live(ctx, ctx.boats, &(&1 != []))
      CodingDriver.open_gate(read)
      items = live(ctx, ctx.boats, &(length(&1) == 2))
      assert %{"kind" => "user", "text" => "Mind the paint"} = List.last(items)
      CodingDriver.open_gate(over)
      assert_receive {:coding_activity, _, boats, :completed} when boats == ctx.boats, @turn_ms
    end

    # The person was told the agent would read it.
    test "says so, with its words, when the turn is stopped before the agent does", ctx do
      %{boats: boats} = ctx
      held = [{:steer, "one"}, {:queued, "one"}, {:hear, "stops"}]
      ending = [{:say, %{type: "result", outcome: "interrupted"}}]
      next_turn(ctx, "harbour", held ++ ending)
      receipt = working(ctx, boats)
      steer = of_turn(receipt, %{"text" => "Mind the paint"})
      assert {:ok, %{"queued" => true}} = Service.call(ctx.s, request(ctx.s, "steer", steer))
      assert {:ok, _} = Service.call(ctx.s, request(ctx.s, "cancel", of_turn(receipt, %{})))
      assert_receive {:coding_activity, _, ^boats, :interrupted}, @turn_ms

      assert [%{kind: "warning", failure: "message_unread", text: "Mind the paint"}] =
               never_read(ctx, boats)
    end
  end

  # No transcript has the words an agent never read, so the session's record of
  # its turns does.
  defp never_read(ctx, id) do
    details = request(ctx.s, "details", %{"task_id" => id})
    {:ok, %{"turns" => turns}} = Service.call(ctx.s, details)
    asked = for %{"turn_ref" => ref} <- turns, do: %{turn_ref: ref, model: nil}
    {:ok, view} = MachineStore.operation({:catalog, {:open, ctx.s, id}}, server: ctx.store)
    {:ok, turns} = MachineStore.operation({:catalog, {:turns, view, asked}}, server: ctx.store)
    Enum.flat_map(turns, &Map.get(&1, :unread, []))
  end

  # A command can run for many minutes, in which a person types more than once
  # and another session writes.
  describe "several steers at once" do
    setup ctx do
      apples = session(ctx, "orchard")
      boats = session(ctx, "harbour")
      delivering(ctx)
      next_turn(ctx, "orchard", sends("Look at the harbour", "Is the hull done?") ++ ends())
      next_turn(ctx, "orchard", ends("Then I go on."))
      %{apples: apples, boats: boats}
    end

    # A turn at work whose CLI holds another session's message, as `one`, and
    # goes on with `steps`.
    defp holding(ctx, steps) do
      held = [{:steer, "one"}, {:queued, "one"}] ++ says("I sand the hull.")
      next_turn(ctx, "harbour", held ++ steps)
      receipt = working(ctx, ctx.boats)
      continue(ctx, ctx.apples)
      live(ctx, ctx.boats, &(length(&1) == 2))
      receipt
    end

    defp steered(ctx, receipt, text),
      do: Service.call(ctx.s, request(ctx.s, "steer", of_turn(receipt, %{"text" => text})))

    test "are the message and each of the owner's, all shown as the agent reads them", ctx do
      %{apples: apples, boats: boats} = ctx
      [read, over] = for name <- ~w(read over), do: gate(ctx, "harbour", name)

      receipt =
        holding(
          ctx,
          [{:steer, "two"}, {:queued, "two"}, {:steer, "three"}, {:queued, "three"}] ++
            [{:gate, "read"}, {:accepted, "one"}, {:accepted, "two"}, {:accepted, "three"}] ++
            [{:gate, "over"} | ends("The hull is done.")]
        )

      for text <- ["Mind the paint", "And the sail"],
          do: assert({:ok, %{"queued" => true}} = steered(ctx, receipt, text))

      assert [_asked, %{"text" => "I sand the hull."}] = live(ctx, boats, &(&1 != []))
      CodingDriver.open_gate(read)
      items = live(ctx, boats, &(length(&1) == 5))

      assert [{"Is the hull done?", ^apples}, {"Mind the paint", nil}, {"And the sail", nil}] =
               for(i <- Enum.drop(items, 2), do: {i["text"], i["from"]["task_id"]})

      CodingDriver.open_gate(over)

      for id <- [boats, apples, apples],
          do: assert_receive({:coding_activity, _, ^id, :completed}, @turn_ms)

      assert List.last(given(ctx, "orchard", "prompts")) == {"answer", "The hull is done."}
      assert never_read(ctx, boats) == []
    end

    test "are each told of once when the turn ends before the agent reads them", ctx do
      %{apples: apples, boats: boats} = ctx
      next_two = [{:steer, "two"}, {:queued, "two"}, {:steer, "three"}, {:queued, "three"}]
      receipt = holding(ctx, next_two ++ ends("Kept at it."))
      next_turn(ctx, "harbour", ends("The hull is done."))

      for text <- ["Mind the paint", "And the sail"],
          do: assert({:ok, %{"queued" => true}} = steered(ctx, receipt, text))

      for id <- [apples, boats, boats, apples],
          do: assert_receive({:coding_activity, _, ^id, :completed}, @turn_ms)

      assert Enum.map(never_read(ctx, boats), & &1.text) == ["Mind the paint", "And the sail"]
      # The message is no word of the owner's: it starts the next turn.
      assert List.last(given(ctx, "harbour", "prompts")) == {"message", "Is the hull done?"}
      assert List.last(given(ctx, "orchard", "prompts")) == {"answer", "The hull is done."}
    end

    test "are refused one by one, and what the CLI holds stays held", ctx do
      %{apples: apples, boats: boats} = ctx
      full = [{:steer, "two"}, {:queued, "two"}, {:steer, "three"}, {:refused, "three"}]
      read = [{:steer, "four"}, {:accepted, "two"}, {:accepted, "four"}, {:accepted, "one"}]
      receipt = holding(ctx, full ++ read ++ ends("The hull is done."))
      assert {:ok, %{"queued" => true}} = steered(ctx, receipt, "Mind the paint")
      assert {:error, :steering_unavailable} = steered(ctx, receipt, "And the sail")
      assert {:ok, taken} = steered(ctx, receipt, "And the mast")
      refute Map.has_key?(taken, "queued")

      for id <- [boats, apples, apples],
          do: assert_receive({:coding_activity, _, ^id, :completed}, @turn_ms)

      assert never_read(ctx, boats) == []
      assert List.last(given(ctx, "orchard", "prompts")) == {"answer", "The hull is done."}
    end
  end

  # The message its CLI held starts no turn of the session the person stopped:
  # it goes into the one they start.
  test "a session its owner stopped takes a message once they write there again", ctx do
    apples = session(ctx, "orchard")
    boats = session(ctx, "harbour")
    delivery = delivering(ctx)
    held = [{:steer, "one"}, {:queued, "one"}] ++ says("I sand the hull.") ++ [{:hear, "stops"}]
    stopped = [{:refused, "one"}, {:say, %{type: "result", outcome: "interrupted"}}]
    next_turn(ctx, "harbour", held ++ stopped)
    next_turn(ctx, "harbour", [{:steer, "one"}, {:accepted, "one"}] ++ ends("The hull is done."))
    next_turn(ctx, "orchard", sends("Look at the harbour", "Is the hull done?") ++ ends())
    next_turn(ctx, "orchard", ends("Then I go on."))
    receipt = working(ctx, boats)
    continue(ctx, apples)
    live(ctx, boats, &(length(&1) == 2))
    assert_receive {:coding_activity, _, ^apples, :completed}, @turn_ms
    assert {:ok, _} = Service.call(ctx.s, request(ctx.s, "cancel", of_turn(receipt, %{})))
    assert_receive {:coding_activity, _, ^boats, :interrupted}, @turn_ms

    # However often the delivery looks, that session rests.
    looks(delivery, :waits)
    assert %{standing: {:waits, "owner_stop"}} = next(ctx, boats)
    assert %{"activity" => "idle"} = row(ctx, boats)
    continue(ctx, boats, "Now go on")

    for id <- [boats, apples],
        do: assert_receive({:coding_activity, _, ^id, :completed}, @turn_ms)

    assert given(ctx, "harbour", "prompts") == ["Look at the harbour", "Keep at it", "Now go on"]
    assert List.last(given(ctx, "harbour", "steers")) == {"message", "Is the hull done?"}
    assert List.last(given(ctx, "orchard", "prompts")) == {"answer", "The hull is done."}
  end

  # Nothing waits that can go, so the delivery starts nothing and looks no more.
  defp idle(delivery) do
    1 = :erlang.trace(delivery, true, [:receive])
    send(delivery, :look)
    assert_receive {:trace, ^delivery, :receive, {_look, {:ok, []}}}, @turn_ms
    1 = :erlang.trace(delivery, false, [:receive])
  end

  # The delivery looks once more, and what it then tried has come to `came`. A
  # look or a try that was under way before is none of that.
  # What Claude Code's list says other apps have open, read a minute on.
  defp terminal(ctx, live) do
    source = %{home: ctx.s.home, owner: ctx.s.owner, vendor: "claude"}
    source = Map.put(source, :executor_id, ctx.s.executor_id)
    read = {live, System.os_time(:second) + 60}
    assert :ok = Shown.take(source, read, ctx.store, ctx.opts[:registry])
  end

  defp looks(delivery, came) do
    1 = :erlang.trace(delivery, true, [:receive])
    %{look: before, jobs: jobs} = :sys.get_state(delivery)
    send(delivery, :look)

    assert_receive {:trace, ^delivery, :receive, {look, {:ok, [_ | _]}}} when look != before,
                   @turn_ms

    assert_receive {:trace, ^delivery, :receive, {job, ^came}} when not is_map_key(jobs, job),
                   @turn_ms

    1 = :erlang.trace(delivery, false, [:receive])
  end

  describe "a turn's own calls" do
    # Either CLI opens its tools with the session, before it has said which
    # session it is.
    test "are answered before the session is bound too, and refused then", ctx do
      steps = [
        {:hear, "opens"},
        {:say, %{type: "tools_unavailable", reason: "The agent did not take them."}},
        {:say, %{type: "tool_call", ref: "early", name: "list_sessions", arguments: %{}}},
        {:hear, "answers"},
        {:say, %{type: "bound", native_id: "native-orchard"}},
        {:hear, "prompts"},
        {:say, %{type: "started", native_turn: "first"}},
        {:say, %{type: "tool_call", ref: "late", name: "list_sessions", arguments: %{}}},
        {:hear, "answers"},
        {:say, %{type: "tool_call", ref: "other", name: "sleep", arguments: %{}}},
        {:hear, "answers"}
      ]

      apples = session(ctx, "orchard")
      script = Enum.join(["set -eu" | Enum.map(steps ++ ends(), &step/1)], "\n")
      next_turn(ctx, "orchard", script)
      continue(ctx, apples)
      assert_receive {:coding_activity, _, ^apples, :completed}, @turn_ms

      assert [
               %{"ref" => "early", "error" => true, "text" => refused},
               %{"ref" => "late", "error" => false, "text" => listed},
               %{"ref" => "other", "error" => true}
             ] = heard(ctx, "orchard", "answers")

      assert refused =~ "has yet to start"
      assert %{"sessions" => []} = Jason.decode!(listed)
    end

    test "count again from none once the owner has a word in the turn", ctx do
      apples = session(ctx, "orchard")
      boats = session(ctx, "harbour")
      TelemetryCapture.attach([[:fermix, :code, :message]], from_task: boats, state: "waiting")
      delivering(ctx)
      tells = sends("Look at the orchard", "The hull is done.", false)
      steered = [{:steer, "one"}, {:accepted, "one"}]
      next_turn(ctx, "harbour", tells ++ steered ++ tells ++ ends())
      told = sends("Look at the harbour", "Is the hull done?", false)
      for steps <- [told ++ ends(), ends(), ends()], do: next_turn(ctx, "orchard", steps)
      continue(ctx, apples)

      assert_receive {:telemetry, _, _, %{depth: 2}}, @turn_ms
      %{"active_turn_id" => turn} = row = row(ctx, boats)
      steer = of_turn(Map.put(row, "turn_id", turn), %{"text" => "Go on with it"})
      assert {:ok, reply} = Service.call(ctx.s, request(ctx.s, "steer", steer))
      refute Map.has_key?(reply, "queued")
      assert_receive {:telemetry, _, _, %{depth: 1}}, @turn_ms

      for id <- [apples, boats, apples, apples],
          do: assert_receive({:coding_activity, _, ^id, :completed}, @turn_ms)
    end
  end

  # Codex takes a tool server only as an address: its driver is given one with
  # the session's own key, and the calls come from Codex itself.
  test "a Codex session calls the engine's listener for as long as it works", ctx do
    start_supervised!({SessionDoor, [name: nil] ++ ctx.opts})
    boats = session(ctx, "harbour")
    apples = session(ctx, "orchard")
    over = gate(ctx, "orchard", "over")
    next_turn(ctx, "orchard", [{:gate, "over"} | ends("Asked.")])
    working(ctx, apples)

    assert %{"type" => "open", "door" => door} = List.last(heard(ctx, "orchard", "opens"))
    assert %{"server" => "fermix_sessions", "url" => url, "token" => token} = door
    refute Map.has_key?(List.last(heard(ctx, "orchard", "opens")), "tools")

    arguments = %{session: boats, message: "Is the hull done?", reply: true}
    asked = %{name: "message_session", arguments: arguments}
    call = %{jsonrpc: "2.0", id: 1, method: "tools/call", params: asked}
    post = fn -> Req.post!(url, json: call, auth: {:bearer, token}, retry: false) end
    assert %{status: 200, body: %{"result" => %{"isError" => false}}} = post.()
    assert %{text: "Is the hull done?", reply: true} = next(ctx, boats)
    assert %{"waiting_for" => [%{"task_id" => ^boats}]} = row(ctx, apples)
    CodingDriver.open_gate(over)
    assert_receive {:coding_activity, _, ^apples, :completed}, @turn_ms
    # The session's process may still be ending as its turn is told of: it then
    # refuses the call itself, and once it is gone nobody has its key.
    late = post.()
    assert late.status == 401 or match?(%{"result" => %{"isError" => true}}, late.body)
  end

  test "a Claude session is opened with the tools' own words", ctx do
    apples = session(ctx, "orchard", "claude")
    assert [%{"type" => "open", "tools" => given} = open] = heard(ctx, "orchard", "opens")
    assert %{"server" => "fermix_sessions", "tools" => [list, message]} = given
    assert %{"name" => "list_sessions", "input_schema" => %{"type" => "object"}} = list
    assert %{"name" => "message_session", "description" => _} = message
    refute Map.has_key?(open, "door")
    assert %{"agent" => "claude"} = row(ctx, apples)
  end

  test "a message another Claude Code session sent by its own means shows as that one's", ctx do
    over = gate(ctx, "orchard", "over")
    from = %{title: "Pears", agent: "claude", kind: "message"}

    said = [
      {:say, %{type: "item", kind: "user", text: "Nobody's words"}},
      {:say, %{type: "item", kind: "user", text: "Ours", from: Map.put(from, :task_id, "t")}},
      {:say, %{type: "item", kind: "user", text: "Pears?", from: from}},
      {:gate, "over"}
    ]

    apples = session(ctx, "orchard")
    next_turn(ctx, "orchard", said ++ ends())
    continue(ctx, apples)
    items = live(ctx, apples, &(length(&1) == 2))
    assert [%{"text" => "Go on"}, %{"text" => "Pears?", "from" => %{"title" => "Pears"}}] = items
    CodingDriver.open_gate(over)
    assert_receive {:coding_activity, _, ^apples, :completed}, @turn_ms
  end
end
