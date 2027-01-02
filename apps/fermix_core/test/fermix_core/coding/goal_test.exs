defmodule FermixCore.Coding.GoalTest do
  @moduledoc """
  A goal of a session, from an app to the harness's program and back: a turn that goes on over
  those the program starts for it, and the goal that its owner sets, goes on with, pauses and
  clears, and every app is told. The program is a Codex of this test's own that keeps a goal
  as Codex 0.180.0 does.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog, only: [capture_log: 1]
  import FermixTestSupport.CodingDriver, only: [request: 3]

  alias FermixCore.Coding.AppWords
  alias FermixCore.Coding.Executor.Delivery
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Grant
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Executor.Shown
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Home.Runs
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.OneShot
  alias FermixCore.Coding.Store.Segments
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig
  alias FermixCore.Harness.Workspace
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodexReaders
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.CodingPeers
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.TelemetryCapture
  alias FermixTestSupport.WireSchema

  @schema Path.expand("../../../priv/companion/coding.schema.json", __DIR__)
          |> File.read!()
          |> Jason.decode!()
  @objective "Label every crate on the quince shelf"
  # How long a run may take, which none here does.
  @limit_ms 30 * 60_000
  @continues ~w(open history options turn fork compact goal update forget)

  # One worker for the file, as an engine has one.
  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup ctx do
    root = SafeRm.make_tmp_dir!("code-goal")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    host = Path.join(root, "private")
    for name <- ~w(private work), do: File.mkdir_p!(Path.join(root, name))
    store = CodingStore.start!()
    db = Path.join(host, "home.db")
    repo = {Repo, name: nil, enabled: true, coding_store: store, database_path: db}
    opts = options(ctx.worker, store, start_supervised!(repo), root)
    s = client("phone", opts)
    {:ok, _} = Registry.register(s.opts[:registry], {:index, s.home, s.owner}, s.device)
    {:ok, work} = Folders.folder(Path.join(root, "work"), s, s.opts)
    machine = &MachineStore.operation({:catalog, &1}, server: store)
    {:ok, [%{revision: rev}]} = machine.({:folders, s, [work]})
    {:ok, :approved} = machine.({:grant, s, work.folder_id, rev})
    # An app from before there were goals, which says no word of them.
    before = client("tablet", Keyword.delete(opts, :draws_goal))
    %{s: s, before: before, work: work, host: host, store: store}
  end

  defp options(worker, store, repo, root) do
    runtime = CodingDriver.options(worker: worker)
    host = Path.join(root, "private")
    File.write!(Path.join(host, "turns"), "0")
    cli = codex(host)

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

    check = fn vendor, _ -> %{vendor: vendor, account_id: "userA", ready: true, state: :ready} end

    vendor = [
      find_executable: fn name -> if name == "codex", do: cli end,
      home: host,
      user: "fixture",
      path: "/bin:/usr/bin",
      codex_home: Path.join(host, "codex-state")
    ]

    Keyword.merge(Keyword.delete(runtime, :prepare),
      repo: repo,
      index: index,
      check: check,
      passive: check,
      computer_name: "Lab",
      always_on?: false,
      enabled?: fn -> true end,
      computers: fn -> {:ok, []} end,
      os_home: root,
      home: host,
      protected: [],
      draws_goal: true,
      draws_compact: true,
      draws_runs: true,
      # No view moves for a goal a second time until a test says that its time has come.
      goal_moves_ms: 600_000,
      attachments: %{max_bytes: 1_000, copy: fn _id -> {:error, :unknown_attachment} end},
      inspect_agent: facts(cli),
      vendor_opts: vendor ++ CodexReaders.start!()
    )
  end

  defp client(device, opts) do
    who = %{device: device, client: :phone, role: :primary, owner: "main", caller: :independent}
    assert {:ok, s, _} = Service.open(who, opts)
    assert {:ok, _} = Service.call(s, request(s, "continue", %{"expected_rev" => 0}))
    s
  end

  defp facts(cli) do
    config = %{
      "approval_policy" => "on-request",
      "sandbox_mode" => "read-only",
      "approvals_reviewer" => "user",
      "model" => "meadow"
    }

    row = %{model: "meadow", label: "Meadow", default: true, overflow: false, efforts: ["high"]}

    fn _task, _opts ->
      {:ok,
       %{
         version: "0.180.0",
         binary: cli,
         config: config,
         requirements: %{},
         plan_mode: true,
         default_model: "meadow",
         models: [row]
       }}
    end
  end

  # Codex in a script. What it keeps of the goal is in the folder `goal`, which each of its
  # processes reads and writes, as Codex's do. A process that has the thread open starts a turn
  # for an active goal by itself, and after each the next, for as long as it is active. A turn
  # says one thing and ends once the test wrote `end-N`, with what the goal is by then, or with
  # nothing to leave it as it is, the first once the thread has its name too. With `late` the
  # turn ends before a goal is cleared, or once it is where the file says `cleared`, and nothing
  # answers. With `mute` nothing answers how a goal stands. What was asked of a process that
  # has the thread is in `asked-open`, and of one that has not in `asked-at-rest`.
  defp codex(host) do
    cli = Path.join(host, "codex")

    File.write!(cli, ~S"""
    #!/bin/sh
    set -eu
    [ "$1" = app-server ]
    keep="$HOME/goal"
    loaded= running= off=
    goal() {
      if [ ! -d "$keep" ]; then printf null; return; fi
      printf '{"threadId":"codex-thread","objective":"%s","status":"%s","tokenBudget":%s,"tokensUsed":%s,"timeUsedSeconds":12,"createdAt":1,"updatedAt":2}' \
        "$(cat "$keep/text")" "$(cat "$keep/status")" "$(cat "$keep/limit")" "$(cat "$keep/used")"
    }
    note() { printf '{"method":"%s","params":{"threadId":"codex-thread",%s}}\n' "$1" "$2"; }
    answer() { printf '{"id":%s,"result":%s}\n' "$id" "$1"; }
    refuse() { printf '{"id":%s,"error":{"code":-32600,"message":"%s"}}\n' "$id" "$1"; }
    active() { [ -d "$keep" ] && [ "$(cat "$keep/status")" = active ]; }
    over() { note turn/completed "\"turn\":{\"id\":\"turn-$1\",\"status\":\"$2\"}"; }
    turns() {
      while :; do
        n=$(($(cat "$HOME/turns") + 1))
        printf '%s' "$n" > "$HOME/turns"
        note turn/started "\"turn\":{\"id\":\"turn-$n\"}"
        waited=0
        while [ ! -e "$HOME/end-$n" ] || [ ! -e "$HOME/named" ]; do
          waited=$((waited + 1))
          [ "$waited" -le 1200 ] || exit 1
          sleep 0.05
        done
        note item/completed "\"turnId\":\"turn-$n\",\"item\":{\"id\":\"said-$n\",\"type\":\"agentMessage\",\"text\":\"Shelf $n is done.\"}"
        note thread/tokenUsage/updated "\"turnId\":\"turn-$n\",\"tokenUsage\":{\"total\":{\"totalTokens\":$((n * 100))}}"
        if [ -d "$keep" ]; then
          [ ! -s "$HOME/end-$n" ] || cp "$HOME/end-$n" "$keep/status"
          printf '%s' "$(($(cat "$keep/used") + 100))" > "$keep/used"
          note thread/goal/updated "\"turnId\":\"turn-$n\",\"goal\":$(goal)"
        fi
        over "$n" completed
        [ -z "$off" ] && active || break
      done
    }
    goes_on() {
      if [ -n "$loaded" ] && [ -z "$off" ] && active; then
        if [ -z "$running" ] || ! kill -0 "$running" 2>/dev/null; then turns & running=$!; fi
      fi
    }
    while IFS= read -r line; do
      id=$(printf '%s\n' "$line" | sed -n 's/^.*"id":\([0-9][0-9]*\).*$/\1/p')
      method=$(printf '%s\n' "$line" | sed -n 's/^.*"method":"\([^"]*\)".*$/\1/p')
      case "$method" in
        initialize|initialized|thread/read|thread/items/list|thread/name/set) ;;
        *) printf '%s\n' "$line" >> "$HOME/asked${loaded:--at-rest}" ;;
      esac
      case "$method" in
        initialized) ;;
        initialize) answer '{"userAgent":"fermix/0.180.0"}' ;;
        thread/read) answer '{"thread":{"id":"codex-thread","historyMode":"paginated","status":{"type":"notLoaded"}}}' ;;
        thread/items/list) answer '{"data":[],"nextCursor":null}' ;;
        thread/name/set) answer '{}'; : > "$HOME/named" ;;
        thread/settings/update) answer '{}' ;;
        thread/start|thread/resume)
          answer "{\"thread\":{\"id\":\"codex-thread\"},\"cwd\":\"$PWD\",\"approvalPolicy\":\"on-request\",\"approvalsReviewer\":\"user\",\"sandbox\":{\"type\":\"readOnly\"},\"model\":\"meadow\",\"modelProvider\":\"openai\"}"
          loaded=-open
          case "$line" in *'"features.goals":false'*) off=1 ;; esac
          goes_on ;;
        turn/start)
          answer "{\"turn\":{\"id\":\"turn-$(($(cat "$HOME/turns") + 1))\"}}"
          turns & running=$! ;;
        turn/interrupt)
          answer '{}'
          kill "$running"
          over "$(cat "$HOME/turns")" interrupted ;;
        thread/goal/get)
          if [ -e "$HOME/mute" ]; then continue; fi
          if [ -e "$HOME/no-goals" ]; then refuse "unknown method"; else answer "{\"goal\":$(goal)}"; fi ;;
        thread/goal/clear)
          if [ -n "$loaded" ] && [ -e "$HOME/late" ]; then
            if [ "$(cat "$HOME/late")" = cleared ]; then
              rm -r "$keep"; note thread/goal/cleared '"turnId":null'
            fi
            printf blocked > "$HOME/ending"; mv "$HOME/ending" "$HOME/end-1"; continue
          fi
          if [ ! -d "$keep" ]; then answer '{"cleared":false}'; continue; fi
          rm -r "$keep"
          answer '{"cleared":true}'
          note thread/goal/cleared '"turnId":null' ;;
        thread/goal/set)
          text=$(printf '%s\n' "$line" | sed -n 's/^.*"objective":"\([^"]*\)".*$/\1/p')
          if [ -n "$text" ]; then
            [ -d "$keep" ] || { mkdir "$keep"; printf 0 > "$keep/used"; }
            printf '%s' "$text" > "$keep/text"
            printf '%s\n' "$line" | sed 's/^.*"tokenBudget":\([0-9a-z]*\).*$/\1/' > "$keep/limit"
          fi
          if [ -e "$HOME/refuses" ]; then refuse "No such goal"; continue; fi
          printf '%s\n' "$line" | sed 's/^.*"status":"\([a-zA-Z]*\)".*$/\1/' > "$keep/status"
          answer "{\"goal\":$(goal)}"
          note thread/goal/updated "\"turnId\":null,\"goal\":$(goal)"
          goes_on ;;
        *) refuse "unknown method" ;;
      esac
    done
    """)

    File.chmod!(cli, 0o700)
    cli
  end

  # Codex ends turn `n` of its own, and the goal is then `status`, or as it was.
  defp ends!(ctx, n, status \\ "") do
    written = Path.join(ctx.host, "ending-#{n}")
    File.write!(written, status)
    File.rename!(written, Path.join(ctx.host, "end-#{n}"))
  end

  # The goal that Codex has of the session, as another app of the owner's left it there.
  defp kept!(ctx, status, more \\ %{}) do
    keep = Path.join(ctx.host, "goal")
    File.mkdir_p!(keep)
    parts = Map.merge(%{"text" => @objective, "limit" => "null", "used" => "300"}, more)

    for {name, said} <- Map.put(parts, "status", status),
        do: File.write!(Path.join(keep, name), said)

    :ok
  end

  defp status(ctx), do: ctx.host |> Path.join("goal/status") |> File.read!() |> String.trim()

  # What was asked of Codex, in its order: of the process that has the thread, or of another.
  defp asked(ctx, which) do
    case File.read(Path.join(ctx.host, "asked-#{which}")) do
      {:ok, lines} ->
        for line <- String.split(lines, "\n", trim: true),
            %{"method" => method} = frame = Jason.decode!(line),
            do: {method, Map.delete(frame["params"], "threadId")}

      {:error, :enoent} ->
        []
    end
  end

  # What a request answers, held to its schema.
  defp call(s, op, fields) do
    assert {:ok, reply} = Service.call(s, request(s, op, fields))
    name = "coding_#{op}_result"
    assert WireSchema.errors(reply, WireSchema.ref(name), @schema) == [], name
    reply
  end

  defp open(s, id), do: call(s, "open", %{"task_id" => id})
  defp live(s, id, seq \\ 0), do: call(s, "live", %{"task_id" => id, "after_seq" => seq})

  # A Send with the policy that the options carry now, for the session `id` or a new one.
  defp send_it(s, place, fields, label \\ nil) do
    {_asked, turn} = placed(s, place)
    menu = menu(s, place)
    row = Enum.find(menu["permissions"], hd(menu["permissions"]), &(&1["label"] == label))
    choice = %{"policy_revision" => menu["policy_revision"], "permission_id" => row["id"]}
    Service.call(s, request(s, "turn", turn |> Map.merge(choice) |> Map.merge(fields)))
  end

  defp menu(s, place), do: call(s, "options", s |> placed(place) |> elem(0))

  defp placed(_s, %{folder_id: folder}) do
    asked = %{"agent" => "codex", "folder_id" => folder}
    {asked, Map.merge(asked, %{"intent" => "start", "expected_rev" => 0})}
  end

  defp placed(s, id) when is_binary(id) do
    row = open(s, id)
    turn = %{"task_id" => id, "intent" => "continue", "expected_rev" => row["revision"]}
    {Map.take(row, ~w(task_id agent folder_id)), turn}
  end

  defp goal(limit \\ nil), do: %{"text" => @objective, "goal" => %{"token_limit" => limit}}
  defp resume, do: %{"intent" => "resume_goal"}

  # A turn of Fermix's in which `turns` of Codex's have begun.
  defp going!(s, place, fields, turns \\ 1) do
    assert {:ok, %{"task_id" => id}} = send_it(s, place, fields)
    # It says so as its session opened, and with each of them.
    for _said <- 0..turns, do: begun!(id)
    id
  end

  defp begun!(id), do: assert_receive({:coding_activity, _, ^id, :running}, 15_000)

  defp over!(s, id, how \\ :completed) do
    assert_receive {:coding_activity, _, ^id, status}
                   when status in [:completed, :failed, :interrupted],
                   15_000

    assert status == how
    open(s, id)
  end

  # A session of one message, at rest, and no goal.
  defp told!(ctx) do
    ends!(ctx, 1)
    id = going!(ctx.s, ctx.work, %{"text" => "Count the crates"})
    over!(ctx.s, id)
    id
  end

  # The turn of Codex's by which the store knows how this one of Fermix's stands.
  defp kept_turn(ctx, id) do
    {:ok, row} = MachineStore.operation({:catalog, {:open, ctx.s, id}}, server: ctx.store)
    row.native_turn
  end

  defp loaded(ctx, id) do
    key = {ctx.s.home, ctx.s.executor_id, ctx.s.owner, id}
    for {pid, _} <- Registry.lookup(ctx.s.opts[:active], key), do: pid
  end

  defp unload!(ctx, id) do
    [pid] = loaded(ctx, id)
    ref = Process.monitor(pid)
    send(pid, :release)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 15_000
  end

  defp change(s, id, action, rev \\ nil) do
    rev = rev || open(s, id)["revision"]

    fields = %{"task_id" => id, "action" => action, "expected_rev" => rev}

    with {:ok, reply} <- Service.call(s, request(s, "goal", fields)) do
      assert WireSchema.errors(reply, WireSchema.ref("coding_goal_result"), @schema) == []
      {:ok, reply}
    end
  end

  # The reply `id` that every app's own tests read.
  defp golden(id) do
    path = Application.app_dir(:fermix_core, "priv/companion/fixtures/coding_replies.jsonl")
    replies = path |> File.stream!() |> Enum.map(&Jason.decode!/1)
    Enum.find(replies, &(&1["request_id"] == id))["result"]
  end

  defp code({:error, reason}) do
    frame = Protocol.error("r1", reason) |> Jason.encode!() |> Jason.decode!()
    frame = Map.put(frame, "coding_v", 2)
    assert WireSchema.errors(frame, WireSchema.ref("coding_error"), @schema) == []
    frame["code"]
  end

  describe "a turn of a session with a goal" do
    test "is one over all that Codex starts for it", ctx do
      %{"models" => [%{"id" => model, "efforts" => [%{"id" => high}]}]} = menu(ctx.s, ctx.work)
      chosen = %{"model_id" => model, "effort_id" => high}
      id = going!(ctx.s, ctx.work, Map.merge(goal(5_000), chosen))

      assert [
               {"thread/start", _},
               {"thread/settings/update", settings},
               {"thread/goal/clear", %{"origin" => "user"}},
               {"thread/goal/set", set}
             ] = asked(ctx, "at-rest") ++ asked(ctx, "open")

      # What a message of theirs would name for its turn, which a goal has no place for.
      assert %{"model" => "meadow", "effort" => "high"} = settings
      assert settings["collaborationMode"]["mode"] == "default"

      assert set == %{
               "objective" => @objective,
               "status" => "active",
               "tokenBudget" => 5_000,
               "origin" => "user"
             }

      ends!(ctx, 1)
      begun!(id)
      ends!(ctx, 2)
      begun!(id)
      refute_received {:coding_activity, _, ^id, :completed}
      assert %{"active_turn_id" => turn, "goal" => %{"state" => "active"}} = open(ctx.s, id)
      assert is_binary(turn)

      # Each of Codex's has its own place in the session, as its history will have it.
      said = for %{"kind" => "reply"} = item <- live(ctx.s, id)["items"], do: item
      assert [one, two] = Enum.map(said, & &1["turn_ref"])
      assert [^one, ^two] = for(n <- 1..2, do: Segments.reference(id, "turn-#{n}"))
      assert kept_turn(ctx, id) == "turn-3"

      ends!(ctx, 3, "complete")
      assert %{"goal" => goal, "failure" => nil} = over!(ctx.s, id)

      assert goal == %{
               "objective" => @objective,
               "state" => "complete",
               "tokens_used" => 300,
               "token_limit" => 5_000,
               "seconds_used" => 12
             }

      # One turn, with what all of Codex's used.
      assert %{"turns" => [ran]} = call(ctx.s, "details", %{"task_id" => id})
      assert %{"status" => "completed", "usage" => %{"total" => 300}} = ran
      refute_received {:coding_activity, _, ^id, :completed}
    end

    test "is stopped with its goal paused first, so that none follows", ctx do
      id = going!(ctx.s, ctx.work, goal())
      %{"revision" => rev, "active_turn_id" => turn} = open(ctx.s, id)
      stop = %{"task_id" => id, "turn_id" => turn, "expected_rev" => rev}
      assert %{"status" => "stopping"} = call(ctx.s, "cancel", stop)
      assert %{"goal" => %{"state" => "paused"}} = over!(ctx.s, id, :interrupted)
      last = Enum.take(asked(ctx, "open"), -2)
      assert [{"thread/goal/set", %{"status" => "paused"}}, {"turn/interrupt", _}] = last
      assert File.read!(Path.join(ctx.host, "turns")) == "1"
    end

    test "is stopped with the engine too, and its goal stays as it is for a later turn", ctx do
      id = going!(ctx.s, ctx.work, goal())
      assert [_pid] = Live.engine_stopping(ctx.s.opts[:registry])
      assert %{"goal" => %{"state" => "active"}} = over!(ctx.s, id, :interrupted)
      assert {"turn/interrupt", _} = List.last(asked(ctx, "open"))

      refute {"thread/goal/set", %{"status" => "paused", "origin" => "user"}} in asked(
               ctx,
               "open"
             )

      assert status(ctx) == "active"
    end

    test "goes on too where another app set the goal, and for an app that knows of none", ctx do
      id = told!(ctx)
      unload!(ctx, id)
      kept!(ctx, "paused")
      going!(ctx.before, id, %{"text" => "Stack them"})
      ends!(ctx, 2, "active")
      begun!(id)
      ends!(ctx, 3, "blocked")
      refute is_map_key(over!(ctx.before, id), "goal")
      assert %{"goal" => %{"state" => "blocked"}} = open(ctx.s, id)
    end

    test "says that the plan is used up where that stopped the goal", ctx do
      id = going!(ctx.s, ctx.work, goal())
      ends!(ctx, 1, "usageLimited")
      assert %{"failure" => "quota", "goal" => goal} = over!(ctx.s, id, :failed)
      assert goal["state"] == "usage_limited"
    end
  end

  describe "a goal that is asked for" do
    # Codex goes on with the numbers of a goal that is there, a done one's too.
    test "after another has its own numbers, and all of its own limit", ctx do
      id = going!(ctx.s, ctx.work, goal(5_000))
      ends!(ctx, 1, "complete")
      assert %{"goal" => %{"state" => "complete", "tokens_used" => 100}} = over!(ctx.s, id)

      second = %{"text" => "Stack the crates", "goal" => %{"token_limit" => 90}}
      assert {:ok, %{"task_id" => ^id}} = send_it(ctx.s, id, second)
      ends!(ctx, 2, "complete")
      assert %{"goal" => goal} = over!(ctx.s, id)

      assert %{"objective" => "Stack the crates", "token_limit" => 90, "tokens_used" => 100} =
               goal
    end

    test "is refused before anything starts where it can be none", ctx do
      id = told!(ctx)
      long = %{goal() | "text" => String.duplicate("a", 4_001)}
      assert {:error, :invalid_field} = send_it(ctx.s, id, long)
      turn = %{"task_id" => id, "intent" => "continue", "expected_rev" => 1}
      most = Map.merge(turn, %{goal() | "text" => String.duplicate("a", 4_000)})
      assert Protocol.validate(request(ctx.s, "turn", most)) == :ok

      for {more, refusal} <- [
            {%{"goal" => %{"token_limit" => 0}}, :invalid_field},
            {%{"goal" => %{}}, :invalid_field},
            {%{"goal" => true}, :invalid_field},
            {%{"command_id" => "skill_1"}, :invalid_field},
            {%{"before_item_id" => "item_1"}, :invalid_field},
            {%{"attach_ids" => ["0123456789abcdef0123456789abcdef"]}, :attachments_unsupported},
            {%{"intent" => "fork"}, :unknown_field}
          ] do
        assert {:error, ^refusal} = send_it(ctx.s, id, Map.merge(goal(), more)), inspect(more)
      end

      refute Enum.any?(asked(ctx, "open"), &match?({"thread/goal/set", _}, &1))
      assert open(ctx.s, id)["active_turn_id"] == nil
    end

    test "goes with no Plan mode, in which Codex goes on with none", ctx do
      id = told!(ctx)
      plan = "Plan · Read-only · You"
      assert {:error, :invalid_permission} = send_it(ctx.s, id, goal(), plan)
      kept!(ctx, "paused")
      assert {:error, :invalid_permission} = send_it(ctx.s, id, resume(), plan)
      assert status(ctx) == "paused"
    end
  end

  test "a session in Plan mode goes on with its goal in the mode that is named for it", ctx do
    id = told!(ctx)
    plan = "Plan · Read-only · You"
    assert {:ok, _} = send_it(ctx.s, id, %{"text" => "Plan the shelf"}, plan)
    for _said <- 1..2, do: begun!(id)
    ends!(ctx, 2)
    over!(ctx.s, id)
    kept!(ctx, "paused")
    %{"permissions" => rows, "selected_permission_id" => own} = menu = menu(ctx.s, id)
    assert %{"label" => ^plan} = Enum.find(rows, &(&1["id"] == own))

    # Its own is Plan, which no goal goes on in.
    {_asked, turn} = placed(ctx.s, id)
    alone = Map.merge(turn, Map.put(resume(), "policy_revision", menu["policy_revision"]))
    assert {:error, :invalid_permission} = Service.call(ctx.s, request(ctx.s, "turn", alone))
    assert {:ok, _} = send_it(ctx.s, id, resume(), "Default · Read-only · You")
    for _said <- 1..2, do: begun!(id)
    assert %{"goal" => %{"state" => "active"}} = open(ctx.s, id)
    ends!(ctx, 3, "complete")
    over!(ctx.s, id)
  end

  # The goal is its owner's: what another session writes is answered, and sets nothing going.
  test "another session's message has a turn of its own, and the goal waits", ctx do
    id = told!(ctx)
    unload!(ctx, id)
    kept!(ctx, "active")
    written!(ctx, id, "Is the shelf done?")
    start_supervised!({Delivery, [name: nil, store: ctx.store] ++ ctx.s.opts})
    begun!(id)
    assert {"thread/resume", opened} = List.keyfind(asked(ctx, "at-rest"), "thread/resume", 0)
    assert opened["config"]["features.goals"] == false
    ends!(ctx, 2)
    assert %{"goal" => %{"state" => "active"}} = over!(ctx.s, id)
    assert File.read!(Path.join(ctx.host, "turns")) == "2"
  end

  # Its words could have the agent set itself a goal, which Codex would go on with there.
  test "another session's message runs in no process that could go on with a goal", ctx do
    id = told!(ctx)
    assert [kept] = loaded(ctx, id)
    written!(ctx, id, "Keep at the shelf until it is done")
    start_supervised!({Delivery, [name: nil, store: ctx.store] ++ ctx.s.opts})
    begun!(id)
    assert [pid] = loaded(ctx, id)
    assert pid != kept
    assert {"thread/resume", opened} = List.keyfind(asked(ctx, "at-rest"), "thread/resume", 0)
    assert opened["config"]["features.goals"] == false
    ends!(ctx, 2)
    over!(ctx.s, id)
    assert loaded(ctx, id) == []
  end

  # Its words go into the session as a message's do. Were the goal to go on with them, the run
  # would not end.
  test "a chat's or a job's run goes on in a turn of its own, and the goal waits", ctx do
    ends!(ctx, 1)
    work = %{agent: "codex", folder: ctx.work.root, text: "Count the crates", limit_ms: @limit_ms}
    assert {:ok, %{task_id: id}} = Runs.start(admitted!(ctx, "hr_quince"), work, ctx.s.opts)
    # It says so as its session opened, and as its turn began.
    for _said <- 0..1, do: begun!(id)
    assert {"thread/start", new} = List.keyfind(asked(ctx, "at-rest"), "thread/start", 0)
    assert new["config"]["features.goals"] == false
    over!(ctx.s, id)
    kept!(ctx, "active")
    more = %{task_id: id, text: "Is the shelf done?", limit_ms: @limit_ms}
    assert {:ok, %{task_id: ^id}} = Runs.go_on(admitted!(ctx, "hr_medlar"), more, ctx.s.opts)
    begun!(id)
    assert {"thread/resume", opened} = List.keyfind(asked(ctx, "at-rest"), "thread/resume", 0)
    assert opened["config"]["features.goals"] == false
    ends!(ctx, 2)
    assert %{"goal" => %{"state" => "active"}} = over!(ctx.s, id)
    assert File.read!(Path.join(ctx.host, "turns")) == "2"
  end

  # Its owner sees how it stands all the same. What it works toward is read of its program.
  test "a run's session whose folder waits for approval says nothing of its goal", ctx do
    {:ok, %{revision: rev}} = catalog(ctx, {:folder, ctx.s, ctx.work.folder_id})
    assert {:ok, {:revoked, _}} = catalog(ctx, {:ungrant, ctx.s, ctx.work.folder_id, rev})
    ends!(ctx, 1)
    work = %{agent: "codex", folder: ctx.work.root, text: "Count the crates", limit_ms: @limit_ms}
    assert {:ok, %{task_id: id}} = Runs.start(admitted!(ctx, "hr_quince"), work, ctx.s.opts)
    for _said <- 0..1, do: begun!(id)
    over!(ctx.s, id)
    kept!(ctx, "active")
    more = %{task_id: id, text: "Is the shelf done?", limit_ms: @limit_ms}
    assert {:ok, %{task_id: ^id}} = Runs.go_on(admitted!(ctx, "hr_medlar"), more, ctx.s.opts)
    begun!(id)
    assert %{"allowed_actions" => ~w(open cancel grant forget)} = at_work = open(ctx.s, id)
    for view <- [at_work, live(ctx.s, id)], do: refute(is_map_key(view, "goal"))
    ends!(ctx, 2)
    view = over!(ctx.s, id)

    assert %{"restriction" => "access_required", "allowed_actions" => ~w(open grant forget)} =
             view

    refute is_map_key(view, "goal")
    refute is_map_key(call(ctx.s, "details", %{"task_id" => id}), "goal")
    assert {:error, :access_required} = change(ctx.s, id, "pause", view["revision"])

    assert {:ok, :approved} = catalog(ctx, {:grant, ctx.s, ctx.work.folder_id, rev + 1})
    assert %{"goal" => %{"state" => "active"}} = open(ctx.s, id)
  end

  defp catalog(ctx, op), do: MachineStore.operation({:catalog, op}, server: ctx.store)

  # A run of the main chat as the home admits one, in the folder of these tests.
  defp admitted!(ctx, id) do
    {:ok, [root]} = Workspace.physical_roots([ctx.work.root])

    run = %{
      id: id,
      vendor: "codex",
      status: "starting",
      worktree_root: root,
      lock_roots: [root],
      origin_kind: "chat",
      origin_session_id: "main-1",
      vendor_config: VendorConfig.fingerprint([root], root)
    }

    admit = {:one_shot, ctx.s.executor_id, {:start, run, OneShot.claim(run, ctx.s.home, 4)}}
    assert {:ok, :reserved} = MachineStore.operation(admit, server: ctx.store)
    run
  end

  describe "a session goes on with a goal" do
    test "that was paused, in a turn with no message and the process that was kept", ctx do
      id = told!(ctx)
      kept!(ctx, "paused")
      assert [pid] = loaded(ctx, id)
      assert {:ok, %{"task_id" => ^id}} = send_it(ctx.s, id, resume())
      begun!(id)
      begun!(id)
      assert %{"goal" => %{"state" => "active"}} = open(ctx.s, id)
      assert for(%{"kind" => "user"} = item <- live(ctx.s, id)["items"], do: item) == []
      assert {"thread/goal/set", set} = List.last(asked(ctx, "open"))
      assert set == %{"status" => "active", "origin" => "user"}

      # It runs as any turn does: it takes the owner's words, and its end asks for a recap.
      assert "steer" in open(ctx.s, id)["allowed_actions"]
      ends!(ctx, 2, "complete")
      over!(ctx.s, id)
      assert loaded(ctx, id) == [pid]
      assert %{"turns" => turns} = call(ctx.s, "details", %{"task_id" => id})
      assert Enum.map(turns, & &1["intent"]) |> Enum.sort() == ~w(resume_goal start)
    end

    test "only where it has one that can go on", ctx do
      id = told!(ctx)
      assert {:error, :goal_unavailable} = send_it(ctx.s, id, resume())

      for status <- ~w(complete budgetLimited) do
        kept!(ctx, status)
        assert {:error, :goal_unavailable} = send_it(ctx.s, id, resume()), status
      end

      File.write!(Path.join(ctx.host, "no-goals"), "")
      assert code(send_it(ctx.s, id, resume())) == "request_failed"
      assert open(ctx.s, id)["active_turn_id"] == nil
    end
  end

  describe "a goal is paused and cleared" do
    test "while the session works toward it, and the turn that runs goes on to its end", ctx do
      id = going!(ctx.s, ctx.work, goal())
      rev = open(ctx.s, id)["revision"]
      assert {:error, {:stale_revision, ^rev}} = change(ctx.s, id, "pause", rev + 1)
      assert status(ctx) == "active"
      assert ~w(pause_goal clear_goal) == of_goal(open(ctx.s, id))

      assert {:ok, %{"accepted" => true, "goal" => %{"state" => "paused"}}} =
               change(ctx.s, id, "pause")

      assert %{"goal" => %{"state" => "paused"}, "active_turn_id" => turn} = row = open(ctx.s, id)
      assert ["clear_goal"] == of_goal(row)
      assert is_binary(turn)
      assert {:error, :goal_unavailable} = change(ctx.s, id, "pause")
      assert {:ok, %{"accepted" => true, "goal" => nil}} = change(ctx.s, id, "clear")
      assert {:error, :goal_unavailable} = change(ctx.s, id, "clear")
      refute_received {:coding_activity, _, ^id, :completed}
      ends!(ctx, 1)
      assert %{"goal" => nil} = over!(ctx.s, id)
      assert File.read!(Path.join(ctx.host, "turns")) == "1"
    end

    test "says so where Codex does not do it, and the turn goes on", ctx do
      id = going!(ctx.s, ctx.work, goal())
      File.write!(Path.join(ctx.host, "refuses"), "")
      assert code(change(ctx.s, id, "pause")) == "request_failed"
      ends!(ctx, 1)
      begun!(id)
      ends!(ctx, 2, "complete")
      over!(ctx.s, id)
    end

    test "at rest, where the turn ended before Codex answered", ctx do
      id = going!(ctx.s, ctx.work, goal())
      File.write!(Path.join(ctx.host, "late"), "")
      assert {:ok, %{"accepted" => true, "goal" => nil}} = change(ctx.s, id, "clear")
      assert %{"goal" => nil, "failure" => nil} = over!(ctx.s, id)

      for which <- ~w(open at-rest) do
        assert for({"thread/goal/clear", _} = asked <- asked(ctx, which), do: asked) != [], which
      end
    end

    test "and is so already, where Codex did it and the turn ended before it said so", ctx do
      id = going!(ctx.s, ctx.work, goal())
      File.write!(Path.join(ctx.host, "late"), "cleared")
      assert {:ok, %{"accepted" => true, "goal" => nil}} = change(ctx.s, id, "clear")
      assert %{"goal" => nil, "failure" => nil} = over!(ctx.s, id)
      assert for({"thread/goal/clear", _} = one <- asked(ctx, "at-rest"), do: one) == []
      assert {:error, :goal_unavailable} = change(ctx.s, id, "clear")
    end

    test "at rest, in a process that does not open the session", ctx do
      id = told!(ctx)
      kept!(ctx, "active", %{"limit" => "5000", "used" => "100"})
      turns = File.read!(Path.join(ctx.host, "turns"))
      assert {:error, {:stale_revision, rev}} = change(ctx.s, id, "pause", 1)
      assert status(ctx) == "active"

      # The process that Fermix kept would go on from what it knew.
      assert [_kept] = loaded(ctx, id)
      assert change(ctx.s, id, "pause", rev) == {:ok, golden("r100")}
      assert loaded(ctx, id) == []
      assert status(ctx) == "paused"
      assert {:ok, %{"goal" => nil}} = change(ctx.s, id, "clear")
      assert {:error, :goal_unavailable} = change(ctx.s, id, "clear")

      changes = for {"thread/goal/" <> what, _} <- asked(ctx, "at-rest"), what != "get", do: what
      assert changes == ~w(set clear)
      assert File.read!(Path.join(ctx.host, "turns")) == turns
      assert open(ctx.s, id)["revision"] == rev
    end

    test "in no session that another app has open", ctx do
      id = told!(ctx)
      kept!(ctx, "active")
      unload!(ctx, id)
      opened_elsewhere!(ctx)
      assert %{"goal" => %{"state" => "active"}, "allowed_actions" => actions} = open(ctx.s, id)
      assert actions -- ~w(open history fork update forget) == []
      assert code(change(ctx.s, id, "pause")) == "held_elsewhere"
      assert code(send_it(ctx.s, id, resume())) == "held_elsewhere"
      assert status(ctx) == "active"
    end
  end

  defp of_goal(%{"allowed_actions" => actions}),
    do: Enum.filter(actions, &String.ends_with?(&1, "_goal"))

  # What Fermix's watch of Codex's locks finds, which is the one word on who has a session open.
  defp opened_elsewhere!(ctx) do
    found = {%{"codex-thread" => :quiet}, System.os_time(:second) + 60}
    assert Shown.take(source(ctx), found, ctx.store, ctx.s.opts[:registry]) == :ok
  end

  defp source(ctx) do
    {:ok, sources} = MachineStore.operation({:catalog, :sources}, server: ctx.store)
    Enum.find(sources, &(&1.vendor == "codex"))
  end

  # A message that waits for session `id`, from a turn of another of the folder's.
  defp written!(ctx, id, text) do
    clock = start_supervised!({Agent, fn -> System.os_time(:second) end})
    peers = %{store: ctx.store, clock: clock, source: source(ctx)}
    work = ctx.work
    place = %{cwd: work.root, root: work.root, folder_id: work.folder_id}
    CodingPeers.seen(peers, "other-thread", Map.merge(place, %{agent: "codex"}))
    rows = CodingPeers.catalog(peers, {:list, peers.source, %{}}).rows
    [other] = for %{title: "other-thread", task_id: other} <- rows, do: other
    r = CodingPeers.running(peers, other, nil, %{agent: "codex"})
    from = CodingPeers.sender(r, Grant.keep(ctx.s))
    ask = %{to: id, text: text, reply: false}
    assert {:ok, _sent} = CodingPeers.message(peers, {:send, peers.source, from, ask})
    CodingPeers.settled(peers, r)
  end

  describe "an app that says it draws goals" do
    test "is told of the session's, and of what can be done with it", ctx do
      id = told!(ctx)
      assert %{"goal" => nil, "allowed_actions" => @continues} = open(ctx.s, id)

      for {status, state, more} <- [
            {"active", "active", ~w(resume_goal pause_goal clear_goal)},
            {"paused", "paused", ~w(resume_goal clear_goal)},
            {"blocked", "blocked", ~w(resume_goal clear_goal)},
            {"usageLimited", "usage_limited", ~w(resume_goal clear_goal)},
            {"budgetLimited", "budget_limited", ~w(clear_goal)},
            {"complete", "complete", ~w(clear_goal)}
          ] do
        kept!(ctx, status, %{"limit" => "9000"})
        assert %{"goal" => goal, "allowed_actions" => actions} = open(ctx.s, id)
        assert %{"state" => ^state, "objective" => @objective, "token_limit" => 9_000} = goal
        assert actions == @continues ++ more, status
        assert call(ctx.s, "details", %{"task_id" => id})["goal"] == goal
      end

      # No list has any of it but the word for a new one.
      assert %{"rows" => [row]} = call(ctx.s, "list", %{})
      assert row["allowed_actions"] == @continues
      refute is_map_key(row, "goal")
    end

    test "is told nothing that Codex did not say, and the session opens", ctx do
      id = told!(ctx)
      unload!(ctx, id)
      File.write!(Path.join(ctx.host, "no-goals"), "")
      assert %{"allowed_actions" => @continues} = row = open(ctx.s, id)
      refute is_map_key(row, "goal")
    end

    # Codex can be at a long history, or not up yet: the session opens without waiting for it.
    @tag timeout: 45_000
    test "is not kept waiting for what Codex has yet to say", ctx do
      id = told!(ctx)
      unload!(ctx, id)
      File.write!(Path.join(ctx.host, "mute"), "")
      s = %{ctx.s | opts: Keyword.put(ctx.s.opts, :goal_ms, 50)}
      assert %{"allowed_actions" => @continues} = row = open(s, id)
      refute is_map_key(row, "goal")
      refute is_map_key(call(s, "details", %{"task_id" => id}), "goal")
    end

    test "has its harness's word for it, where the computer takes its own", ctx do
      hello = fn s -> call(s, "refresh", %{})["agents"] end
      assert %{"goal" => true} = Enum.find(hello.(ctx.s), &(&1["vendor"] == "codex"))
      refute Enum.any?(hello.(ctx.s), &(&1["vendor"] == "claude" and is_map_key(&1, "goal")))
      refute Enum.any?(hello.(ctx.before), &is_map_key(&1, "goal"))
      assert AppWords.takes?(ctx.s, :goal)
    end

    test "sees a view of a turn move for its goal once in a while, and its last word then", ctx do
      id = going!(ctx.s, ctx.work, goal())
      %{"seq" => from, "goal" => %{"tokens_used" => 0}} = live(ctx.s, id)
      ends!(ctx, 1)
      begun!(id)
      ends!(ctx, 2)
      begun!(id)

      # Two replies: the goal moved nothing of its own.
      assert %{"seq" => seq, "goal" => %{"tokens_used" => 200}} = live(ctx.s, id)
      assert seq - from == 2
      [pid] = loaded(ctx, id)
      send(pid, :goal_moves)
      assert %{"seq" => moved, "items" => []} = live(ctx.s, id, seq)
      assert moved == seq + 1
      send(pid, :goal_moves)
      assert %{"seq" => ^moved} = live(ctx.s, id, moved)
      ends!(ctx, 3, "complete")
      over!(ctx.s, id)
    end
  end

  # History has no goal's words, so an app pairs them with none of its messages.
  test "the message a turn began with says that it is a goal, to every app", ctx do
    first = fn s, id -> hd(live(s, id)["items"]) end
    id = going!(ctx.s, ctx.work, goal())
    for s <- [ctx.s, ctx.before], do: assert(%{"kind" => "user", "goal" => true} = first.(s, id))
    ends!(ctx, 1, "complete")
    over!(ctx.s, id)

    assert ^id = going!(ctx.s, id, %{"text" => "Count the crates"})
    assert %{"kind" => "user", "text" => "Count the crates"} = asked = first.(ctx.s, id)
    refute is_map_key(asked, "goal")
    ends!(ctx, 2)
    over!(ctx.s, id)
  end

  test "an app that says nothing of goals is told of none, in a session that has one", ctx do
    id = told!(ctx)
    kept!(ctx, "paused")
    row = open(ctx.before, id)
    assert row["allowed_actions"] == List.delete(@continues, "goal")

    for view <- [row, call(ctx.before, "details", %{"task_id" => id})],
        do: refute(is_map_key(view, "goal"))

    assert %{"rows" => [listed]} = call(ctx.before, "list", %{})
    assert listed["allowed_actions"] == List.delete(@continues, "goal")

    assert {:ok, _} = send_it(ctx.s, id, resume())
    begun!(id)
    begun!(id)
    refute is_map_key(live(ctx.before, id), "goal")
    refute Enum.any?(open(ctx.before, id)["allowed_actions"], &(&1 =~ "goal"))
    ends!(ctx, 2, "complete")
    over!(ctx.s, id)
  end

  # The words are the owner's, as their messages are.
  test "no log and no trace has the goal's words", ctx do
    log =
      capture_log(fn ->
        id = going!(ctx.s, ctx.work, goal())
        "code_" <> _ = run = "code_" <> open(ctx.s, id)["active_turn_id"]
        ends = [[:fermix, :harness, :run_complete], [:fermix, :harness, :run_error]]
        TelemetryCapture.attach(ends, run_id: run)
        File.write!(Path.join(ctx.host, "refuses"), "")
        assert {:error, _} = change(ctx.s, id, "pause")
        ends!(ctx, 1, "blocked")
        over!(ctx.s, id)
        assert_receive {:telemetry, _event, measured, meta}
        refute inspect({measured, meta}, limit: :infinity) =~ "quince shelf"
        File.write!(Path.join(ctx.host, "no-goals"), "")
        open(ctx.s, id)
        assert {:error, _} = change(ctx.s, id, "clear")
      end)

    assert log =~ "goal"
    refute log =~ "quince shelf"
  end
end
