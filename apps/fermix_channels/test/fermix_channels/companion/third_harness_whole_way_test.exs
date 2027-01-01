defmodule FermixChannels.Companion.ThirdHarnessWholeWayTest do
  @moduledoc """
  A session of a harness that nothing else in the tree names, from the hello of an app to the
  notice of its result, and once more on a computer linked to the app's home. Nothing stands
  in for a part between them: the app is a socket, the check, the menus, the index, the store,
  the live owner, the worker, the driver, the tail and the link are the ones an engine runs,
  and only the harness's program is a script.

  `FermixTestSupport.PaperHarness` gives its records the names Codex gives its own. Read as
  another harness its session would show that one's items, start that one's program or find
  no history, so each step here says what only its own answer gives.
  """
  # A linked computer's relay uses names that are the VM's.
  use ExUnit.Case, async: false

  alias FermixChannels.Companion.CodeDispatcher
  alias FermixChannels.Companion.Endpoint
  alias FermixChannels.Test.TwoEngines
  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Home.Follow
  alias FermixCore.CommandRunner
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.PaperHarness
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.WireSchema

  @schema Application.app_dir(:fermix_core, "priv/companion/coding.schema.json")
          |> File.read!()
          |> Jason.decode!()

  @project "github.com/harbor-lab/ledger-api"

  # A turn starts its own process and reads its folder: a busy machine takes seconds for each.
  @frame_ms 20_000

  # What `paper` prints of a turn is what it writes on the sheet it names. What it says on its
  # error output is on neither, and has the form of a record of the turn on purpose.
  @program ~S"""
  #!/bin/sh
  set -eu
  case "${1-}" in
    --version) echo "paper 3.1.4"; exit 0 ;;
    who) echo "folder@example.test"; exit 0 ;;
    left) cat "$HOME/left"; exit 0 ;;
  esac
  printf '%s\n' "$PWD" "$@" >> "$HOME/ran"
  sheet=$(cat "$HOME/sheet")
  say() { printf '%s\n' "$1"; printf '%s\n' "$1" >> "$HOME/.paper/sheets/$sheet.sheet"; }
  say '{"type":"sheet","id":"'"$sheet"'","by":"folder-2"}'
  say '{"type":"folding","turn":"f-1"}'
  echo '{"type":"torn","id":"e1","turn":"f-1","why":"a crease in the paper"}' >&2
  say '{"type":"commandExecution","id":"c1","turn":"f-1","status":"completed","command":"crease","aggregatedOutput":"crisp"}'
  say '{"type":"agentMessage","id":"m1","turn":"f-1","text":"A crane."}'
  IFS= read -r passed < "$HOME/gate"
  if [ "$sheet" = s-1 ]; then
    say '{"type":"folded","turn":"f-1"}'
  else
    say '{"type":"spent","turn":"f-1","word":"quota","why":"No paper is left today."}'
  fi
  """

  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup do
    root = SafeRm.make_tmp_dir!("third-harness-whole-way")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    File.mkdir_p!(Path.join(root, ".paper/sheets"))
    File.write!(Path.join(root, ".paper/token"), "invented")
    File.write!(Path.join(root, "left"), "20\n")
    File.write!(Path.join(root, "sheet"), "s-1\n")
    File.write!(Path.join(root, "paper"), @program)
    File.chmod!(Path.join(root, "paper"), 0o755)
    {_, 0} = System.cmd("mkfifo", [Path.join(root, "gate")])

    checkout = Path.join(root, "Accounts")
    File.mkdir_p!(checkout)
    git(checkout, ~w(init -q -b main))
    git(checkout, ["config", "remote.origin.url", "git@github.com:harbor-lab/ledger-api.git"])
    %{root: root}
  end

  test "an app runs a session of it on its home's own computer, from its hello to the notice",
       ctx do
    store = CodingStore.start!()
    registry = registry!()
    computer = computer(ctx, store, registry, false)
    home = [computer_name: "Garden VM", repo: repo!(ctx, store), registry: registry]
    ctx = Map.put(ctx, :socket, endpoint!(computer |> Keyword.merge(home), registry))

    whole_way!(ctx, "Garden VM")
  end

  test "an app of the home runs one on a computer linked to it, from its hello to the notice",
       ctx do
    there = CodingStore.start!()
    computer = computer(ctx, there, registry!(), true)
    engines = TwoEngines.start!(switches: [:coding], coding: [store: there] ++ computer)

    registry = registry!()

    home = [
      computer_name: "Garden VM",
      repo: repo!(ctx, CodingStore.start!()),
      registry: registry,
      active: registry,
      enabled?: fn -> true end,
      epoch: 3,
      passive: fn vendor, _ -> %{vendor: vendor, ready: false, state: :missing} end,
      check: fn _, _ -> flunk("the home ran a linked computer's program") end,
      computers: fn -> {:ok, [TwoEngines.computer(engines)]} end,
      call_opts: TwoEngines.call_opts(engines)
    ]

    start_supervised!({Follow, [name: nil] ++ home})
    ctx = Map.put(ctx, :socket, endpoint!(home, registry))

    whole_way!(ctx, "studio Mac")
  end

  # What an owner does in an app, and what the app is sent for it, on the computer `name`.
  defp whole_way!(ctx, name) do
    app = hello!(ctx, name, %{agents_v: 1, notices_v: 1, usage_v: 1})
    assert {"paper", "Paper Harness"} in app.agents
    assert "paper" in continue!(app)
    ready = ask(app, "check", %{"agent" => "paper"})
    assert %{"vendor" => "paper", "ready" => true, "version" => "3.1.4"} = ready
    assert %{"limits" => [%{"length" => "Day", "used" => 20, "mark" => "ok"}]} = ready["usage"]
    assert %{"entries" => []} = ask(app, "inbox")

    id = start!(app, "Fold a crane")
    running!(app, id)
    passed!(ctx)

    noticed!(app, id)
    ran = ctx.root |> Path.join("ran") |> File.read!() |> String.split("\n", trim: true)
    assert [folder, "fold", "--", "Fold a crane"] = ran
    assert Path.basename(folder) == "Accounts"

    read!(ctx, app, id)
    listed!(app, id)
    drawn!(ctx, app)

    # There is no paper left for the next, and the app is told that of the plan as well.
    {swan, day} = spent!(ctx, app, "s-2", 1_804_150_800)
    passed!(ctx)
    limited!(app, swan, day)
    frame!(app, &plan?(&1, day))
    refute Enum.any?(Process.get(app.socket, []), &plan?(&1, day))

    {heron, later} = spent!(ctx, app, "s-3", 1_804_237_200)

    # An app that says nothing of other harnesses starts none of it, and has its session.
    plain = hello!(ctx, name, %{})
    assert plain.agents == [{"codex", "Codex"}, {"claude", "Claude Code"}]
    refute "paper" in continue!(plain)
    listed!(plain, id)
    assert %{"agent" => "paper", "title" => title} = ask(plain, "open", %{"task_id" => id})
    assert title =~ "Fold a crane"

    # It draws no plan either, so there is none for it.
    File.write!(Path.join(ctx.root, "left"), "90\n")
    assert %{"ready" => true} = ready = ask(plain, "check", %{"agent" => "paper"})
    refute is_map_key(ready, "usage")
    unasked = for %{"type" => type} <- Process.get(plain.socket, []), do: type
    for type <- ~w(coding_usage_changed coding_options_changed), do: refute(type in unasked)

    # Which limit a turn of it ran into is told with the turn, so to this app too, and no more.
    File.write!(Path.join(ctx.root, "left"), "100 until 1804237200\n")
    passed!(ctx)
    limited!(plain, heron, later)
    refute Enum.any?(Process.get(plain.socket, []), &(&1["type"] == "coding_usage_changed"))
  end

  # The program goes on to the end of its turn.
  defp passed!(ctx),
    do: :ok = ctx.root |> Path.join("gate") |> CodingDriver.open_gate() |> File.close()

  # A turn that runs on `sheet` until it is let to its end, for which no paper is left by then,
  # and the limit as an app is to be told it.
  defp spent!(ctx, app, sheet, opens_at) do
    File.write!(Path.join(ctx.root, "sheet"), sheet <> "\n")
    File.write!(Path.join(ctx.root, "left"), "100 until #{opens_at}\n")
    id = start!(app, "Fold a bird")
    day = %{"length" => "Day", "used" => 100, "mark" => "used_up", "opens_at" => opens_at}
    {id, day}
  end

  defp plan?(frame, limit),
    do: frame["type"] == "coding_usage_changed" and frame["usage"]["limits"] == [limit]

  # The turn names its limit wherever an app reads how it failed.
  defp limited!(app, id, limit) do
    view = named!(app, id)
    assert %{"last_result" => "failed", "failure" => "quota", "limits_reached" => [^limit]} = view
    assert view["vendor_message"] == "No paper is left today."

    for op <- ~w(details history) do
      assert %{"turns" => [turn]} = ask(app, op, %{"task_id" => id})
      assert {op, turn["failure"], turn["limits_reached"]} == {op, "quota", [limit]}
    end
  end

  # The session as its last turn names a limit: read again at each change of its row, and once
  # the app is told to read the list anew.
  defp named!(app, id) do
    row!(app, id)
    view = ask(app, "open", %{"task_id" => id})
    ask(app, "close", %{"task_id" => id})
    refute view["last_result"] == "completed"

    if is_map_key(view, "limits_reached") do
      view
    else
      frame!(app, fn frame ->
        frame["resync"] == true or
          (frame["type"] == "coding_rows" and find(frame["rows"], "task_id", id) != nil)
      end)

      named!(app, id)
    end
  end

  # More of its plan is used, and the app that draws it is told so beside its answer.
  defp drawn!(ctx, app) do
    File.write!(Path.join(ctx.root, "left"), "80\n")
    assert %{"usage" => usage} = ask(app, "check", %{"agent" => "paper"})
    assert %{"limits" => [%{"used" => 80, "mark" => "close"}]} = usage
    told = frame!(app, &(&1["type"] == "coding_usage_changed" and &1["usage"] == usage))
    assert WireSchema.errors(told, WireSchema.ref("coding_usage_changed"), @schema) == []
    assert %{"agent" => "paper", "executor_id" => id} = told
    assert id == app.executor_id
  end

  # A new session in the folder, with whatever its menus have, as an owner picks it.
  defp start!(app, text) do
    %{"folders" => folders} = ask(app, "folders")
    assert %{"folder_id" => folder, "revision" => rev} = find(folders, "name", "Accounts")

    assert %{"approved" => true} =
             ask(app, "grant", %{"folder_id" => folder, "expected_rev" => rev})

    place = %{"folder_id" => folder, "agent" => "paper"}
    menus = ask(app, "options", place)
    # Paper has no menus. Both of the first two have models and permissions to choose from.
    assert %{"models" => [], "permissions" => [], "policy_revision" => revision} = menus

    turn = %{"intent" => "start", "text" => text, "expected_rev" => 0}
    turn = place |> Map.merge(turn) |> Map.put("policy_revision", revision)
    assert %{"task_id" => id} = ask(app, "turn", turn)
    id
  end

  # The turn as it runs: its items as its own driver makes them of the program's records.
  defp running!(app, id) do
    assert %{"agent" => "paper"} = ask(app, "open", %{"task_id" => id})
    items = live!(app, id, "m1")
    assert ["sheet-c1", "sheet-m1"] = for(%{"item_id" => "sheet-" <> _ = i} <- items, do: i)
    assert %{"command" => "paper crease"} = find(items, "item_id", "sheet-c1")
    # Its program was told all it will be, so the turn takes no more words.
    row = row!(app, id)
    assert %{"agent" => "paper", "allowed_actions" => ["open", "history", "cancel"]} = row
    ask(app, "close", %{"task_id" => id})
  end

  # The app read its inbox before, so the result comes to it unasked.
  defp noticed!(app, id) do
    said = &(&1["type"] == "coding_inbox_changed" and Enum.any?(&1["entries"], fn _ -> true end))
    assert %{"entries" => [entry], "sessions" => 1} = frame!(app, said)
    assert %{"task_id" => ^id, "agent" => "paper", "status" => "completed"} = entry
    # And the notice of that result, for the app to show over whatever else it has open.
    assert %{"notice_id" => notice} = frame!(app, &(&1["type"] == "coding_notice"))
    assert notice == entry["notice_id"]
    assert %{"entries" => [%{"task_id" => ^id, "agent" => "paper"}]} = ask(app, "inbox")
  end

  # What it said, from the sheet its program wrote, and what somebody writes there after.
  defp read!(ctx, app, id) do
    view = ask(app, "open", %{"task_id" => id, "history" => true})
    assert %{"tail" => true, "last_result" => "completed", "model" => "folder-2"} = view
    assert ["sheet-c1", "sheet-m1"] = Enum.map(view["history"]["items"], & &1["item_id"])
    assert %{"items" => [ran, reply]} = ask(app, "history", %{"task_id" => id})
    assert %{"command" => "paper crease", "output_id" => output} = ran
    assert %{"item_id" => "sheet-m1", "text" => "A crane."} = reply
    printed = ask(app, "preview", %{"task_id" => id, "file_id" => output, "view" => "output"})

    fetch =
      printed |> Map.take(["blob_id", "sha256"]) |> Map.merge(%{"task_id" => id, "offset" => 0})

    assert %{"data" => data, "done" => true} = ask(app, "blob", fetch)
    assert Base.decode64!(data) == "paper: crisp"

    later = ~s({"type":"agentMessage","id":"m2","turn":"f-2","text":"And a swan."}\n)
    File.write!(Path.join(ctx.root, ".paper/sheets/s-1.sheet"), later, [:append])
    assert %{"text" => "And a swan."} = find(live!(app, id, "m2"), "item_id", "sheet-m2")
    ask(app, "close", %{"task_id" => id})
  end

  # Paper does not work in the folder, so its row has the folder's project and no more of it.
  # It has no way to copy a session, which both of the first two have.
  defp listed!(app, id) do
    assert %{"agent" => "paper", "last_result" => "completed", "git" => git} = row = row!(app, id)
    assert "turn" in row["allowed_actions"]
    refute "fork" in row["allowed_actions"]
    assert %{"repository" => @project, "branch" => nil, "changed" => nil, "commit" => nil} = git
  end

  defp row!(app, id) do
    assert %{"rows" => rows} = ask(app, "list")
    assert %{} = find(rows, "task_id", id)
  end

  # What the app has of the session's live view, once the record `last` is in it.
  defp live!(app, id, last) do
    %{"items" => items} = ask(app, "live", %{"task_id" => id, "after_seq" => 0})

    if find(items, "item_id", "sheet-" <> last) do
      items
    else
      said = frame!(app, &(&1["type"] == "coding_changed" and &1["task_id"] == id))
      refute said["status"] in ~w(failed stopped unknown tail_ended), inspect(said)
      live!(app, id, last)
    end
  end

  defp find(rows, key, value), do: Enum.find(rows, &(&1[key] == value))

  # --- the app ------------------------------------------------------------------

  defp hello!(ctx, name, more) do
    {:ok, socket} =
      :gen_tcp.connect({:local, String.to_charlist(ctx.socket)}, 0, [
        :binary,
        active: false,
        packet: :line,
        buffer: 1_048_576
      ])

    on_exit(fn -> :gen_tcp.close(socket) end)
    hello = %{type: "client_hello", scope: "code", protocol_version: 8, coding_v: 2}
    :ok = :gen_tcp.send(socket, Jason.encode!(Map.merge(hello, more)) <> "\n")
    app = %{socket: socket}
    assert %{} = said = frame!(app, &(&1["type"] == "coding_hello"))
    target = find(said["targets"], "name", name) || continued!(app, name)

    Map.merge(app, %{
      executor_id: target["executor_id"],
      binding_revision: target["binding_revision"],
      window: said["action_window"],
      agents: Enum.map(target["agents"], &{&1["vendor"], &1["label"]})
    })
  end

  # A linked computer comes once the home's own Continue there has ended.
  defp continued!(app, name) do
    here = &(&1["type"] == "coding_targets" and find(&1["targets"], "name", name) != nil)
    find(frame!(app, here)["targets"], "name", name)
  end

  # The harnesses the computer is said to have once the owner chose it.
  defp continue!(app) do
    assert %{"agents" => agents} = ask(app, "continue", %{"expected_rev" => 0})
    Enum.map(agents, & &1["vendor"])
  end

  defp ask(app, op, fields \\ %{}) do
    %{"request_id" => id} = request = CodingDriver.request(app, op, fields)
    :ok = :gen_tcp.send(app.socket, Jason.encode!(request) <> "\n")

    case frame!(app, &(&1["request_id"] == id)) do
      %{"type" => "coding_result", "result" => result} ->
        shape = WireSchema.ref("coding_#{op}_result")
        assert {op, []} == {op, WireSchema.errors(result, shape, @schema)}
        result

      refused ->
        flunk("#{op}: #{inspect(refused)}")
    end
  end

  # The next frame that `wanted` takes. Those before it are kept for whoever wants them.
  defp frame!(%{socket: socket} = app, wanted) do
    kept = Process.get(socket, [])

    case Enum.split_while(kept, &(!wanted.(&1))) do
      {before, [frame | rest]} ->
        Process.put(socket, before ++ rest)
        frame

      {_, []} ->
        assert {:ok, line} = :gen_tcp.recv(socket, 0, @frame_ms)
        assert length(kept) < 100, "a hundred frames, and none of them the one waited for"
        Process.put(socket, kept ++ [Jason.decode!(line)])
        frame!(app, wanted)
    end
  end

  # --- the engines --------------------------------------------------------------

  # The computer that has the harness, which finds no other program than its own.
  defp computer(ctx, store, registry, linked?) do
    program = Path.join(ctx.root, "paper")

    vendor = [
      home: ctx.root,
      path: "/usr/bin:/bin",
      user: "someone",
      system_root: ctx.root,
      worker: ctx.worker,
      find_executable: fn name -> if name == "paper", do: program end
    ]

    mark = &Host.mark(&1, vendor)

    given =
      [worker: ctx.worker]
      |> CodingDriver.options()
      |> Keyword.drop([:prepare, :holds, :registry, :ask_usage])

    index =
      start_supervised!(
        {Index,
         name: nil,
         store: store,
         registry: registry,
         linked?: linked?,
         enabled?: fn -> true end,
         profile_mark: mark,
         account_check: given[:account_check],
         source_opts: vendor}
      )

    Keyword.merge(given,
      harnesses: [Harness.Codex, Harness.Claude, PaperHarness],
      index: index,
      registry: registry,
      vendor_opts: vendor,
      profile_mark: mark,
      enabled?: fn -> true end,
      os_home: ctx.root,
      home: Path.join(ctx.root, "private"),
      protected: [],
      # How often a tail looks at the file it follows.
      every_ms: 50,
      total_memory_bytes: 64 * 1024 ** 3
    )
  end

  defp registry! do
    name = :"whole_way_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: name}, id: name)
    name
  end

  defp repo!(ctx, store) do
    path = Path.join(ctx.root, "home.db")
    start_supervised!({Repo, name: nil, enabled: true, database_path: path, coding_store: store})
  end

  # The home's own door for its apps, whose path a test connects to.
  defp endpoint!(coding, registry) do
    path = Path.join(System.tmp_dir!(), "fermix-way-#{System.unique_integer([:positive])}.sock")
    on_exit(fn -> SafeRm.rm(path) end)

    connection = [
      task_supervisor: start_supervised!({Task.Supervisor, []}),
      registry: registry,
      scope: :all,
      daemon_os_pid: String.to_integer(System.pid()),
      request_opts: [engine_role: %{role: :primary, primary: nil}],
      primary_epoch: fn -> {:ok, 3} end,
      move_in_progress: fn -> :none end,
      coding: Keyword.put(coding, :always_on?, false),
      inbox: nil,
      takes_files: false
    ]

    push = fn _ -> flunk("no phone is paired") end
    start_supervised!({CodeDispatcher, [name: nil, epoch: 3, push: push] ++ coding})

    connections =
      start_supervised!(
        Supervisor.child_spec({DynamicSupervisor, strategy: :one_for_one}, id: :connections)
      )

    opts = [name: nil, socket_path: path, connection_supervisor: connections]
    start_supervised!({Endpoint, [connection_opts: connection] ++ opts})
    path
  end

  defp git(dir, args) do
    opts = [
      cwd: dir,
      env_mode: :replace,
      env: [{"HOME", dir}, {"GIT_CONFIG_NOSYSTEM", "1"}, {"PATH", "/usr/bin:/bin"}],
      timeout_ms: 10_000
    ]

    assert {:ok, %{exit: 0}} =
             CommandRunner.run(System.find_executable("git"), ["-C", dir | args], opts)
  end
end
