defmodule FermixCore.Coding.OpenHistoryTest do
  @moduledoc """
  A session opened with its newest history page, over the real service: what
  is written between the two reads is on the page, in what follows it, or in
  both, never in neither.
  """
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodexReaders
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.PagedCodex
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.WireSchema
  import FermixTestSupport.CodingDriver, only: [request: 3]

  @session CodingDriver.claude_session()
  @schema Path.expand("../../../priv/companion/coding.schema.json", __DIR__)
          |> File.read!()
          |> Jason.decode!()

  defmodule Between do
    @moduledoc """
    Stands before a server and passes every call on, holding the first one
    `picks?` matches until the test says `{:pass, from, request}`.
    """
    use GenServer

    def start_link({server, test, picks?}),
      do: GenServer.start_link(__MODULE__, %{server: server, test: test, picks?: picks?})

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call(request, from, %{picks?: picks?} = s) do
      if picks?.(request) do
        send(s.test, {:held, self(), from, request})
        {:noreply, %{s | picks?: fn _ -> false end}}
      else
        pass(s, from, request)
      end
    end

    @impl true
    def handle_cast(request, s) do
      GenServer.cast(s.server, request)
      {:noreply, s}
    end

    @impl true
    def handle_info({:pass, from, request}, s), do: pass(s, from, request)

    defp pass(s, from, request) do
      send(s.server, {:"$gen_call", from, request})
      {:noreply, s}
    end
  end

  # One worker for the file, as an engine has one.
  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup %{worker: worker} do
    root = SafeRm.make_tmp_dir!("coding-open-history")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    project = Path.join(root, "orchard")
    private = Path.join(root, "private")
    for dir <- [Path.join(project, ".git"), private], do: File.mkdir_p!(dir)
    # The CLIs' own home, where no folder of the owner's is.
    profile = SafeRm.make_tmp_dir!("coding-open-history-profile")
    on_exit(fn -> SafeRm.rm_rf!(profile) end)
    store = CodingStore.start!()
    database = Path.join(private, "home.db")

    repo =
      start_supervised!(
        {Repo, name: nil, enabled: true, coding_store: store, database_path: database}
      )

    runtime = CodingDriver.options(worker: worker)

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

    check = fn v, _ -> %{vendor: v, account_id: "userA", ready: true, state: :ready} end

    # The tick is the test's to deliver.
    vendor =
      [
        claude_config_dir: profile,
        home: profile,
        user: "owner",
        path: "/bin:/usr/bin",
        system_root: profile,
        worker: runtime[:worker],
        every_ms: 3_600_000,
        find_executable: fn name -> if name == "codex", do: Path.join(profile, "codex") end
      ] ++ CodexReaders.start!()

    opts =
      runtime ++
        [
          repo: repo,
          index: index,
          check: check,
          passive: check,
          computer_name: "Lab",
          always_on?: false,
          enabled?: fn -> true end,
          computers: fn -> {:ok, []} end,
          os_home: root,
          home: private,
          vendor_opts: vendor,
          protected: []
        ]

    who = %{device: "desk", client: :desktop, role: :primary, owner: "main", caller: :independent}
    assert {:ok, s, _} = Service.open(who, opts)
    assert {:ok, _} = Service.call(s, request(s, "continue", %{"expected_rev" => 0}))
    {:ok, _} = Registry.register(opts[:registry], {:index, s.home, s.owner}, s.client)
    transcript = Path.join(profile, "projects/orchard/#{@session}.jsonl")
    File.mkdir_p!(Path.dirname(transcript))
    %{s: s, store: store, profile: profile, project: project, transcript: transcript}
  end

  test "what a terminal writes while its session opens is on the page or follows it, under one ID",
       ctx do
    write(ctx, [user("u1", "Count the crates"), said("a1", "Twelve"), user("u2", "And baskets?")])
    id = terminal(ctx, "claude", ctx.transcript)
    s = held_at(ctx.s, :tails, &match?({:start_child, _}, &1))
    s = held_at(s, :store, &match?({:sql, :operation, [{:catalog, {:turns, _, _}}]}, &1))
    opening = Task.async(fn -> open(s, id, %{"history" => true}) end)

    # The tail has its place, and the page is not read.
    assert_receive {:held, tails, from, start}, 15_000
    write(ctx, [said("a2", "Six")])
    send(tails, {:pass, from, start})
    # The page is read, and not answered.
    assert_receive {:held, store, from, turns}, 15_000
    write(ctx, [said("a3", "Shall I go on?")])
    send(store, {:pass, from, turns})

    assert %{"tail" => true, "items" => [], "history" => page} = Task.await(opening, 30_000)
    assert %{"items" => shown, "next_cursor" => nil, "turns" => [first, second]} = page
    assert texts(shown) == ["Count the crates", "Twelve", "And baskets?", "Six"]
    assert [_, _, ref, ref] = Enum.map(shown, & &1["turn_ref"])
    assert [first["turn_ref"], second["turn_ref"]] == [hd(shown)["turn_ref"], ref]

    tick(ctx, id)
    assert %{"items" => followed} = call(ctx.s, "live", %{"task_id" => id, "after_seq" => 0})
    assert texts(followed) == ["Six", "Shall I go on?"]
    assert hd(followed)["item_id"] == List.last(shown)["item_id"]
    assert Enum.map(followed, & &1["turn_ref"]) == [ref, ref]
  end

  test "a turn that ends while its session opens is whole on the page, under the live view's IDs",
       ctx do
    {_, 0} = System.cmd("mkfifo", [Path.join(ctx.project, "finish")])

    steps = [
      :handshake,
      :started,
      {:frame, frame(said("a1", "Counting"))},
      {:gate, "finish"},
      {:frame, frame(said("a2", "Twelve"))},
      {:frame, frame(%{"type" => "result", "subtype" => "success", "is_error" => false})}
    ]

    id = turn(ctx, steps)
    :ok = until_said(ctx.s, id, "Counting")
    write(ctx, [said("a1", "Counting")])
    s = held_at(ctx.s, :tails, &match?({:start_child, _}, &1))
    opening = Task.async(fn -> open(s, id, %{"history" => true}) end)

    assert_receive {:held, tails, from, start}, 15_000
    write(ctx, [said("a2", "Twelve")])
    gate = CodingDriver.open_gate(Path.join(ctx.project, "finish"))
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    :ok = File.close(gate)
    send(tails, {:pass, from, start})

    assert %{"items" => live, "history" => page} = Task.await(opening, 30_000)
    assert %{"items" => [asked | rest], "turns" => [ended]} = page
    assert asked["kind"] == "user" and texts(rest) == ["Counting", "Twelve"]
    assert %{"status" => "completed", "failure" => nil, "ended_at" => at} = ended
    assert is_integer(at) and ended["turn_ref"] == asked["turn_ref"]
    counting = Enum.find(live, &(&1["text"] == "Counting"))
    assert Map.take(counting, ~w(item_id turn_ref)) == Map.take(hd(rest), ~w(item_id turn_ref))
    refute "Twelve" in texts(live)
  end

  # Claude Code runs a steer its agent had not read as its turn ended as a
  # further turn of its own, in the turn Fermix still runs.
  test "a turn that went on with a late steer is two of Fermix's own on the page", ctx do
    done = {:frame, frame(%{"type" => "result", "subtype" => "success", "is_error" => false})}
    steered = [{:read, "steer"}, {:lifecycle, "queued"}]
    later = [{:lifecycle, "started"}, {:frame, frame(said("a2", "Six baskets"))}, done]
    id = turn(ctx, at_work("Twelve") ++ steered ++ [done] ++ later)
    :ok = until_said(ctx.s, id, "Twelve")
    write(ctx, [said("a1", "Twelve")])
    assert %{"queued" => true} = steer(ctx, id, "And the baskets")
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000

    assert %{"items" => items, "turns" => [first, second]} =
             call(ctx.s, "history", %{"task_id" => id})

    # The script's transcript has "asked" for each message it was sent.
    assert texts(items) == ["asked", "Twelve", "asked"]
    assert [one, one, two] = Enum.map(items, & &1["turn_ref"])
    assert [first["turn_ref"], second["turn_ref"]] == [one, two]

    for turn <- [first, second] do
      assert %{"status" => "completed", "failure" => nil, "started_at" => from} = turn
      assert is_integer(from) and is_integer(turn["ended_at"])
    end
  end

  # The reply to the steer reaches the app that sent it alone.
  test "a steer the CLI still holds is in every app's view until its agent reads it", ctx do
    script =
      at_work("Counting") ++
        [{:read, "steer"}, {:lifecycle, "queued"}, {:gate, "step"}, {:lifecycle, "started"}] ++
        [{:read, "stop"}]

    {_, 0} = System.cmd("mkfifo", [Path.join(ctx.project, "step")])
    id = turn(ctx, script)
    :ok = until_said(ctx.s, id, "Counting")
    write(ctx, [said("a1", "Counting")])
    before = call(ctx.s, "live", %{"task_id" => id, "after_seq" => 0})
    refute Map.has_key?(before, "queued")
    text = String.duplicate("é", 3_000)
    assert %{"queued" => true} = steer(ctx, id, text)
    past = before["seq"]
    assert_receive {:coding_progress, _, ^id, at} when at > past, 15_000

    held = call(ctx.s, "live", %{"task_id" => id, "after_seq" => before["seq"]})
    assert held["seq"] > before["seq"] and held["items"] == [] and held["resync"] == false
    assert held["queued"] == [%{"text" => String.duplicate("é", 2_048), "truncated" => true}]
    assert open(ctx.s, id, %{})["queued"] == held["queued"]

    gate = CodingDriver.open_gate(Path.join(ctx.project, "step"))
    :ok = until_said(ctx.s, id, text)
    :ok = File.close(gate)
    read = call(ctx.s, "live", %{"task_id" => id, "after_seq" => held["seq"]})
    assert [%{"kind" => "user", "text" => ^text}] = read["items"]
    refute Map.has_key?(read, "queued")
  end

  # The person was told the agent would read it, and no transcript has it.
  test "a steer its turn ended without reading is on the page after the turn, with its words",
       ctx do
    id =
      turn(
        ctx,
        at_work("Counting") ++ [{:read, "steer"}, {:lifecycle, "queued"}, {:read, "stop"}]
      )

    :ok = until_said(ctx.s, id, "Counting")
    write(ctx, [said("a1", "Counting")])
    assert %{"accepted" => true, "queued" => true} = steer(ctx, id, "And the baskets")
    %{"active_turn_id" => turn, "revision" => rev} = open(ctx.s, id, %{})
    stop = %{"task_id" => id, "turn_id" => turn, "expected_rev" => rev}
    assert {:ok, _} = Service.call(ctx.s, request(ctx.s, "cancel", stop))
    assert_receive {:coding_activity, _, ^id, :interrupted}, 15_000

    # The script's transcript opens another turn with the Stop it was sent.
    assert %{"items" => items, "turns" => [only, _]} = call(ctx.s, "history", %{"task_id" => id})
    assert [%{"kind" => "user"}, %{"kind" => "reply"}, unread, %{"kind" => "user"}] = items
    assert %{"kind" => "warning", "failure" => "message_unread", "status" => "failed"} = unread
    assert unread["failure_message"] == Protocol.failure_message("message_unread")
    assert unread["text"] == "And the baskets"
    assert unread["turn_ref"] == only["turn_ref"] and only["status"] == "stopped"

    # Another page of that turn has the same item, which an app joins by its ID.
    newest = call(ctx.s, "history", %{"task_id" => id, "limit" => 2})
    assert [%{"kind" => "reply"}, ^unread, %{"kind" => "user"}] = newest["items"]
    older = %{"task_id" => id, "cursor" => newest["next_cursor"]}
    assert [%{"kind" => "user"}, ^unread] = call(ctx.s, "history", older)["items"]
  end

  test "a warning Claude Code saved has the sentence for its failure on the page", ctx do
    refused = %{"error" => "rate_limit", "isApiErrorMessage" => true}
    unnamed = %{"isApiErrorMessage" => true}

    write(ctx, [
      user("u1", "Count the crates"),
      Map.merge(said("a1", "Rate limited"), refused),
      Map.merge(said("a2", "Something else"), unnamed)
    ])

    id = terminal(ctx, "claude", ctx.transcript)
    page = call(ctx.s, "history", %{"task_id" => id})
    assert [%{"kind" => "user"}, named, other] = page["items"]
    assert %{"kind" => "warning", "failure" => "rate_limited"} = named
    assert named["vendor_message"] == "Rate limited"
    assert named["failure_message"] == Protocol.failure_message("rate_limited")
    assert other["kind"] == "warning"
    refute is_map_key(other, "failure") or is_map_key(other, "failure_message")
  end

  # A Claude Code that says when it takes a message, at work on its first.
  defp at_work(words),
    do: [:handshake, :started, {:lifecycle, "started"}, {:frame, frame(said("a1", words))}]

  defp steer(ctx, id, text) do
    %{"active_turn_id" => turn, "revision" => rev} = open(ctx.s, id, %{})
    asked = %{"task_id" => id, "turn_id" => turn, "expected_rev" => rev, "text" => text}
    call(ctx.s, "steer", asked)
  end

  # Fermix's own turn is over and the tail that waited for it has yet to see
  # that, so its app's next page is read where the tail starts again.
  test "the newest page after a Fermix turn starts the session's tail again before it is read",
       ctx do
    write(ctx, [user("u1", "Count the crates")])
    id = terminal(ctx, "claude", ctx.transcript)
    assert %{"tail" => true} = open(ctx.s, id, %{})
    running = start_supervised!({Agent, fn -> :ok end})
    key = {ctx.s.home, ctx.s.executor_id, ctx.s.owner, id}
    active = ctx.s.opts[:active]
    {:ok, _} = Agent.get(running, fn _ -> Registry.register(active, key, nil) end)
    tick(ctx, id)
    write(ctx, [said("a1", "Twelve")])
    :ok = Agent.get(running, fn _ -> Registry.unregister(active, key) end)

    s = held_at(ctx.s, :store, &match?({:sql, :operation, [{:catalog, {:turns, _, _}}]}, &1))
    reading = Task.async(fn -> call(s, "history", %{"task_id" => id}) end)
    assert_receive {:held, store, from, turns}, 15_000
    write(ctx, [said("a2", "And six baskets")])
    send(store, {:pass, from, turns})
    assert %{"items" => shown} = Task.await(reading, 30_000)
    assert texts(shown) == ["Count the crates", "Twelve"]

    tick(ctx, id)
    assert %{"items" => followed} = call(ctx.s, "live", %{"task_id" => id, "after_seq" => 0})
    assert texts(followed) == ["And six baskets"]
  end

  test "a Codex session opens with its page from one read of one app-server", ctx do
    rollout = codex(ctx)
    id = terminal(ctx, "codex", rollout)
    assert %{"tail" => true, "history" => page} = open(ctx.s, id, %{"history" => true})
    assert %{"items" => [asked, reply], "turns" => [turn], "next_cursor" => nil} = page
    assert texts([asked, reply]) == ["Count the crates", "Twelve"]
    assert turn["turn_ref"] == reply["turn_ref"]

    # The tail's place and the page's newest item are one read of it.
    assert [{"initialize", _}, {"initialized", _}, {"thread/read", _}, newest, older] =
             PagedCodex.asked(ctx.profile)

    assert {"thread/items/list", %{"limit" => 1, "cursor" => nil}} = newest
    assert {"thread/items/list", %{"cursor" => cursor}} = older
    assert is_binary(cursor)
  end

  test "an open's page takes the request's limit, and its cursor reads on as any page's", ctx do
    write(ctx, [user("u1", "Count the crates"), said("a1", "Twelve")])
    id = terminal(ctx, "claude", ctx.transcript)
    asked = %{"history" => true, "limit" => 1}
    assert %{"history" => %{"items" => [reply], "next_cursor" => next}} = open(ctx.s, id, asked)
    older = call(ctx.s, "history", %{"task_id" => id, "cursor" => next})
    assert texts(older["items"] ++ [reply]) == ["Count the crates", "Twelve"]
    assert hd(older["items"])["turn_ref"] == reply["turn_ref"]
  end

  test "an open that asks for no page reads none and says nothing of one", ctx do
    write(ctx, [user("u1", "Count the crates")])
    id = terminal(ctx, "claude", ctx.transcript)

    for asked <- [%{}, %{"history" => false}] do
      opened = open(ctx.s, id, asked)
      assert opened["tail"] == true
      refute Map.has_key?(opened, "history") or Map.has_key?(opened, "history_error")
    end
  end

  test "a history that cannot be read opens the session without it, and says why", ctx do
    id = terminal(ctx, "claude", ctx.transcript)
    opened = open(ctx.s, id, %{"history" => true})
    assert %{"history" => nil, "history_error" => "history_unavailable"} = opened
    assert opened["task_id"] == id and "history" in opened["allowed_actions"]
    refute opened["tail"]
  end

  # The longest reply JSON makes of the longest text, in the live view and on
  # the page. Its script reads it from a file, being past any argument's size.
  test "a page that would pass one line beside a long live view is read on its own", ctx do
    words = String.duplicate(~s("), 262_144)
    File.write!(Path.join(ctx.project, "reply"), Jason.encode!(frame(said("a1", words))) <> "\n")
    printed = "printf '%s\\n' 'the reply' >&2"

    from_file = fn script ->
      assert String.contains?(script, printed)
      String.replace(script, printed, "cat reply")
    end

    id = turn(ctx, [:handshake, :started, {:stderr, "the reply"}, {:read, "rest"}], from_file)
    :ok = until_said(ctx.s, id, words)
    write(ctx, [said("a1", words)])
    opened = open(ctx.s, id, %{"history" => true})
    assert %{"history" => nil, "history_error" => "frame_too_large", "tail" => true} = opened
    assert words in texts(opened["items"])
    assert %{"items" => shown} = call(ctx.s, "history", %{"task_id" => id})
    assert words in texts(shown)
  end

  defp open(s, id, asked), do: call(s, "open", Map.put(asked, "task_id", id))

  defp call(s, op, attrs) do
    assert {:ok, reply} = Service.call(s, request(s, op, attrs))
    assert WireSchema.errors(reply, WireSchema.ref("coding_#{op}_result"), @schema) == []
    reply
  end

  # `s` with the first call to one of its servers that `picks?` matches held.
  defp held_at(s, :store, picks?), do: %{s | store: between(s.store, picks?)}

  defp held_at(s, :tails, picks?),
    do: %{s | opts: Keyword.update!(s.opts, :tails, &between(&1, picks?))}

  defp between(server, picks?) do
    child = {Between, {server, self(), picks?}}
    start_supervised!(Supervisor.child_spec(child, id: make_ref()))
  end

  defp granted(s) do
    assert %{"folders" => [%{"folder_id" => folder, "revision" => rev}]} =
             call(s, "folders", %{})

    call(s, "grant", %{"folder_id" => folder, "expected_rev" => rev})
    folder
  end

  # A session a terminal has open, as a scan of `agent`'s sessions finds it.
  defp terminal(ctx, agent, path) do
    _folder = granted(ctx.s)
    {:ok, sources} = MachineStore.operation({:catalog, :sources}, server: ctx.store)
    source = Enum.find(sources, &(&1.vendor == agent))
    {:ok, folder} = Folders.folder(ctx.project, source, ctx.s.opts)

    fields = %{
      native_id: @session,
      agent: agent,
      source: "cli",
      source_path: path,
      title: "Orchard count",
      holder: "external",
      quiet: false,
      updated_at: 1
    }

    page = {:catalog, {:page, source, [Map.merge(folder, fields)], nil, :complete}}
    assert {:ok, 1} = MachineStore.operation(page, server: ctx.store)
    assert %{"rows" => [%{"task_id" => id}]} = call(ctx.s, "list", %{})
    id
  end

  # A turn of Fermix's own, its Claude Code scripted.
  defp turn(ctx, steps, edit \\ & &1) do
    scripted = CodingDriver.provider("claude", steps, %{history: ctx.transcript})

    prepare = fn task, request, opts ->
      {:ok, %{argv: ["-c", script]} = launch} = scripted.(task, request, opts)
      {:ok, %{launch | argv: ["-c", edit.(script)]}}
    end

    s = %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, prepare)}

    asked = %{
      "text" => "Count the crates",
      "intent" => "start",
      "agent" => "claude",
      "folder_id" => granted(s),
      "expected_rev" => 0
    }

    assert %{"task_id" => id} = call(s, "turn", asked)
    id
  end

  # Until the running turn's live view holds `words`: each change of it
  # reaches the test as progress.
  defp until_said(s, id, words) do
    unless words in texts(call(s, "live", %{"task_id" => id, "after_seq" => 0})["items"]) do
      assert_receive {:coding_progress, _, ^id, _}, 15_000
      until_said(s, id, words)
    end

    :ok
  end

  # The tick's timer never fires in a test: deliver it, then wait for the
  # read it started.
  defp tick(%{s: s}, id) do
    key = {:tail, s.home, s.executor_id, s.owner, s.actor, s.stream, id}
    [{tail, _}] = Registry.lookup(s.opts[:active], key)
    {token, _timer} = :sys.get_state(tail).tick
    send(tail, {:tick, token})

    with {reader, _monitor, _kind} <- :sys.get_state(tail).reading do
      ref = Process.monitor(reader)
      assert_receive {:DOWN, ^ref, :process, ^reader, _}, 10_000
    end

    :sys.get_state(tail)
  end

  defp texts(items), do: for(%{"text" => text} <- items, do: text)

  defp user(id, text), do: %{"type" => "user", "uuid" => id, "message" => %{"content" => text}}

  defp said(id, text) do
    message = %{"model" => "meadow-5-2", "content" => [%{"type" => "text", "text" => text}]}
    %{"type" => "assistant", "uuid" => id, "message" => message}
  end

  defp frame(row), do: Map.put(row, "session_id", @session)

  defp write(ctx, rows) do
    lines =
      for row <- rows,
          do: [
            Jason.encode!(Map.merge(row, %{"sessionId" => @session, "cwd" => ctx.project})),
            "\n"
          ]

    File.write!(ctx.transcript, lines, [:append])
  end

  # A Codex rollout, and a stand-in app-server that gives its one turn's items.
  defp codex(ctx) do
    rollout = Path.join(ctx.profile, ".codex/sessions/2026/12/18/rollout-x.jsonl")
    File.mkdir_p!(Path.dirname(rollout))
    File.write!(rollout, ~s({"type":"session_meta"}\n))
    said = %{"type" => "text", "text" => "Count the crates"}

    items = [
      %{"type" => "userMessage", "id" => "u1", "content" => [said]},
      %{"type" => "agentMessage", "id" => "m1", "text" => "Twelve"}
    ]

    PagedCodex.install!(ctx.profile, @session)
    PagedCodex.write!(ctx.profile, for(item <- items, do: {"turn-1", item}))
    rollout
  end
end
