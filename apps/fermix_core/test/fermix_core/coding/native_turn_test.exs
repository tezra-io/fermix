defmodule FermixCore.Coding.NativeTurnTest do
  @moduledoc """
  A turn through the real worker, the real Claude Code or Codex driver and
  the real live owner, fed by a script of the vendor's own frames.
  """
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Index
  alias FermixCore.Coding.Live
  alias FermixCore.Coding.Service
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.SafeRm
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]

  @session CodingDriver.claude_session()

  setup do
    root = SafeRm.make_tmp_dir!("coding-native")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    project = Path.join(root, "work")
    File.mkdir_p!(Path.join(project, ".git"))
    private = Path.join(root, "private")
    File.mkdir_p!(private)
    store = CodingStore.start!()

    repo =
      start_supervised!(
        {Repo,
         name: nil,
         enabled: true,
         coding_store: store,
         database_path: Path.join(private, "home.db")}
      )

    runtime = CodingDriver.options()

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
          protected: []
        ]

    who = %{device: "phone", client: :phone, role: :primary, owner: "main", caller: :independent}
    assert {:ok, s, _} = Service.open(who, opts)
    assert {:ok, _} = Service.call(s, request(s, "continue", %{"expected_rev" => 0}))
    {:ok, _} = Registry.register(opts[:registry], {:index, s.home, s.owner}, s.device)
    %{s: s, project: project}
  end

  # Starts a turn for `agent` whose CLI is `steps`; returns its receipt.
  defp start(ctx, agent, steps) do
    s = %{ctx.s | opts: Keyword.put(ctx.s.opts, :prepare, CodingDriver.provider(agent, steps))}

    assert {:ok, %{folders: [%{folder_id: folder, revision: rev}]}} =
             Service.call(s, request(s, "folders"))

    grant = request(s, "grant", %{"folder_id" => folder, "expected_rev" => rev})
    assert {:ok, _} = Service.call(s, grant)

    turn = %{
      "text" => "Check the totals",
      "intent" => "start",
      "agent" => agent,
      "account_id" => "userA",
      "folder_id" => folder,
      "expected_rev" => 0
    }

    assert {:ok, receipt} = Service.call(s, request(s, "turn", turn))
    receipt
  end

  defp detail(ctx, id) do
    assert {:ok, view} = Service.call(ctx.s, request(ctx.s, "open", %{"task_id" => id}))
    view
  end

  # Answers the one live card with the choice of `kind`.
  defp answer(ctx, receipt, kind) do
    assert %{pending: [card], revision: rev} = detail(ctx, receipt.task_id)
    choice = Enum.find(card.choices, &(&1.kind == kind))

    answer =
      request(ctx.s, "answer", %{
        "task_id" => receipt.task_id,
        "turn_id" => receipt.turn_id,
        "expected_rev" => rev,
        "decision_id" => card.decision_id,
        "choice_id" => choice.id,
        "digest" => card.digest
      })

    Service.call(ctx.s, answer)
  end

  defp lines(ctx, name) do
    ctx.project
    |> Path.join(name)
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  defp claude(frame), do: Map.put(frame, "session_id", @session)

  defp claude_result,
    do:
      claude(%{
        "type" => "result",
        "subtype" => "success",
        "is_error" => false,
        "usage" => %{"input_tokens" => 10, "output_tokens" => 4}
      })

  defp codex(method, params),
    do: %{"method" => method, "params" => Map.put(params, "threadId", "thread-A")}

  test "a Claude helper's approved step resolves its card and the turn completes", ctx do
    helper = %{"type" => "tool_use", "id" => "task-1", "name" => "Task", "input" => %{}}
    asked = %{"tool_name" => "Bash", "tool_use_id" => "b9", "input" => %{"command" => "make"}}
    ran = %{"type" => "tool_result", "tool_use_id" => "b9", "content" => "ok"}
    reported = %{"type" => "tool_result", "tool_use_id" => "task-1", "content" => "done"}

    steps = [
      :handshake,
      :started,
      {:frame, claude(%{"type" => "assistant", "message" => %{"content" => [helper]}})},
      {:frame,
       %{
         "type" => "control_request",
         "request_id" => "req-1",
         "request" => Map.put(asked, "subtype", "can_use_tool")
       }},
      {:read, "answers"},
      {:frame,
       claude(%{
         "type" => "user",
         "parent_tool_use_id" => "task-1",
         "message" => %{"content" => [ran]}
       })},
      {:frame, claude(%{"type" => "user", "message" => %{"content" => [reported]}})},
      {:frame, claude_result()}
    ]

    receipt = start(ctx, "claude", steps)
    id = receipt.task_id
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert {:ok, %{accepted: true}} = answer(ctx, receipt, "allow_once")
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert %{last_result: "completed", failure: nil, pending: []} = detail(ctx, id)

    assert [%{"response" => %{"request_id" => "req-1", "response" => %{"behavior" => "allow"}}}] =
             lines(ctx, "answers")
  end

  test "a Codex helper's approved command resolves its card and the turn completes", ctx do
    activity = fn kind ->
      %{
        "item" => %{
          "type" => "subAgentActivity",
          "kind" => kind,
          "agentThreadId" => "helper-1",
          "agentPath" => "/root/count"
        },
        "turnId" => "turn-A"
      }
    end

    ask = %{
      "id" => 7,
      "method" => "item/commandExecution/requestApproval",
      "params" => %{"threadId" => "helper-1", "turnId" => "helper-turn", "command" => "make"}
    }

    resolved = %{
      "method" => "serverRequest/resolved",
      "params" => %{"threadId" => "helper-1", "requestId" => 7}
    }

    done = %{"turn" => %{"id" => "turn-A", "status" => "completed"}}

    steps = [
      :handshake,
      :started,
      {:frame, codex("item/started", activity.("started"))},
      {:frame, ask},
      {:read, "answers"},
      {:frame, resolved},
      {:frame, codex("item/completed", activity.("completed"))},
      {:frame, codex("turn/completed", done)}
    ]

    receipt = start(ctx, "codex", steps)
    id = receipt.task_id
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert {:ok, %{accepted: true}} = answer(ctx, receipt, "allow_once")
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert %{last_result: "completed", failure: nil, pending: []} = detail(ctx, id)
    assert [%{"id" => 7, "result" => %{"decision" => "accept"}}] = lines(ctx, "answers")
  end

  test "a Codex turn records the model it was rerouted to, not the one it asked for", ctx do
    rerouted = %{
      "turnId" => "turn-A",
      "fromModel" => "fixture-model",
      "toModel" => "fixture-safer",
      "reason" => "highRiskCyberActivity"
    }

    done = %{"turn" => %{"id" => "turn-A", "status" => "completed"}}

    steps = [
      :handshake,
      :started,
      {:frame, codex("model/rerouted", rerouted)},
      {:frame, codex("turn/completed", done)}
    ]

    receipt = start(ctx, "codex", steps)
    id = receipt.task_id
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert %{last_result: "completed", observed_model: "fixture-safer"} = detail(ctx, id)
  end

  defp steer(ctx, receipt, text) do
    rev = detail(ctx, receipt.task_id).revision

    Service.call(
      ctx.s,
      request(ctx.s, "steer", %{
        "task_id" => receipt.task_id,
        "turn_id" => receipt.turn_id,
        "expected_rev" => rev,
        "text" => text
      })
    )
  end

  test "a steer Codex refuses as its turn ends leaves the turn to its own outcome", ctx do
    ask = %{
      "id" => 7,
      "method" => "item/commandExecution/requestApproval",
      "params" => %{"threadId" => "thread-A", "turnId" => "turn-A", "command" => "make"}
    }

    refused = %{"id" => 4, "error" => %{"code" => -32_600, "message" => "no active turn"}}
    done = %{"turn" => %{"id" => "turn-A", "status" => "completed"}}

    steps = [
      :handshake,
      :started,
      {:frame, ask},
      {:read, "answers"},
      {:frame, codex("serverRequest/resolved", %{"requestId" => 7})},
      {:read, "steers"},
      {:frame, refused},
      {:frame, codex("turn/completed", done)}
    ]

    receipt = start(ctx, "codex", steps)
    id = receipt.task_id
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert {:ok, %{accepted: true}} = answer(ctx, receipt, "allow_once")
    assert_receive {:coding_activity, _, ^id, :resolved}, 15_000
    assert {:error, :steering_unavailable} = steer(ctx, receipt, "Also check the log")
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert %{last_result: "completed", failure: nil} = detail(ctx, id)
    assert [%{"id" => 4, "method" => "turn/steer"}] = lines(ctx, "steers")
  end

  defp live_items(ctx, id) do
    live = request(ctx.s, "live", %{"task_id" => id, "after_seq" => 0})
    assert {:ok, %{items: items}} = Service.call(ctx.s, live)
    Enum.filter(items, &(&1["kind"] == "user"))
  end

  # A running Codex turn whose one approval is answered, so its native turn
  # has started, then answers the steer it reads with `reply`.
  defp steered(ctx, reply) do
    ask = %{
      "id" => 7,
      "method" => "item/commandExecution/requestApproval",
      "params" => %{"threadId" => "thread-A", "turnId" => "turn-A", "command" => "make"}
    }

    steps = [
      :handshake,
      :started,
      {:frame, ask},
      {:read, "answers"},
      {:frame, codex("serverRequest/resolved", %{"requestId" => 7})},
      {:read, "steers"},
      {:frame, reply},
      {:read, "rest"}
    ]

    receipt = start(ctx, "codex", steps)
    id = receipt.task_id
    assert_receive {:coding_activity, _, ^id, :needs_input}, 15_000
    assert {:ok, %{accepted: true}} = answer(ctx, receipt, "allow_once")
    assert_receive {:coding_activity, _, ^id, :resolved}, 15_000
    {receipt, steer(ctx, receipt, "Also check the log")}
  end

  defp stop(ctx, receipt) do
    id = receipt.task_id

    stop =
      request(ctx.s, "cancel", %{
        "task_id" => id,
        "turn_id" => receipt.turn_id,
        "expected_rev" => detail(ctx, id).revision
      })

    assert {:ok, %{status: "stopping"}} = Service.call(ctx.s, stop)
    assert_receive {:coding_activity, _, ^id, :interrupted}, 15_000
  end

  test "a steer is shown as the owner's words only once Codex takes it", ctx do
    taken = %{"id" => 4, "result" => %{"turnId" => "turn-A"}}
    assert {receipt, {:ok, %{accepted: true}}} = steered(ctx, taken)
    assert [%{"text" => "Also check the log"}] = live_items(ctx, receipt.task_id)
    stop(ctx, receipt)
  end

  test "a steer Codex refuses while its turn runs is refused and never shown", ctx do
    refused = %{"id" => 4, "error" => %{"code" => -32_600, "message" => "turn mismatch"}}
    assert {receipt, {:error, :steering_unavailable}} = steered(ctx, refused)
    assert [] = live_items(ctx, receipt.task_id)
    stop(ctx, receipt)
  end

  test "a steer still unanswered when the turn ends is refused, never shown", ctx do
    done = codex("turn/completed", %{"turn" => %{"id" => "turn-A", "status" => "completed"}})
    assert {receipt, {:error, :steering_unavailable}} = steered(ctx, done)
    id = receipt.task_id
    assert_receive {:coding_activity, _, ^id, :completed}, 15_000
    assert %{last_result: "completed", failure: nil} = detail(ctx, id)
  end

  # Ends the running turn `id` with `result`, as its worker manager delivers it.
  defp worker_exit(ctx, id, result) do
    s = ctx.s
    assert [{live, _}] = Registry.lookup(s.opts[:active], {s.home, s.executor_id, s.owner, id})
    %{stream: %{ref: ref}} = :sys.get_state(live)
    send(live, {:command_host_exit, ref, result})
  end

  test "the worker's own reason for ending a turn reaches the turn's row", ctx do
    receipt = start(ctx, "claude", [:handshake, :started, {:read, "rest"}])
    id = receipt.task_id
    assert_receive {:coding_activity, _, ^id, :running}, 15_000
    worker_exit(ctx, id, {:error, {:subscriber_stalled, 2_097_300}})
    assert_receive {:coding_activity, _, ^id, :failed}, 15_000
    assert %{last_result: "failed", failure: "subscriber_stalled"} = detail(ctx, id)
  end

  test "a CLI that exits without a result leaves its last words, redacted, in the log", ctx do
    words = "error: unknown option '--permission-mode' (key sk-ant-api03-Zq8xVb2LmT4wRy7uNc5Pk1)"

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        receipt = start(ctx, "claude", [:handshake, :started, {:stderr, words}, {:exit, 3}])
        id = receipt.task_id
        assert_receive {:coding_activity, _, ^id, :failed}, 15_000
        assert %{last_result: "failed", failure: "incomplete_result"} = detail(ctx, id)
      end)

    assert log =~ "the CLI exited 3 without a result"
    assert log =~ "error: unknown option '--permission-mode'"
    refute log =~ "Zq8xVb2LmT4wRy7uNc5Pk1"
  end

  test "a cleanup the worker could not confirm leaves the turn unknown, in its words", ctx do
    receipt = start(ctx, "claude", [:handshake, :started, {:read, "rest"}])
    id = receipt.task_id
    assert_receive {:coding_activity, _, ^id, :running}, 15_000
    worker_exit(ctx, id, {:error, {:cleanup_unconfirmed, :process_group}})
    assert_receive {:coding_activity, _, ^id, :unknown}, 15_000
    assert %{last_result: "unknown", failure: "cleanup_unconfirmed"} = detail(ctx, id)
  end

  test "a Stop while the worker is still starting is answered at once and ends the turn", ctx do
    worker = ctx.s.opts[:worker]
    :ok = :sys.suspend(worker)
    receipt = start(ctx, "claude", [:handshake, :started, {:read, "rest"}])
    id = receipt.task_id

    stop =
      request(ctx.s, "cancel", %{
        "task_id" => id,
        "turn_id" => receipt.turn_id,
        "expected_rev" => detail(ctx, id).revision
      })

    assert {:ok, %{status: "stopping"}} = Service.call(ctx.s, stop)
    :ok = :sys.resume(worker)
    assert_receive {:coding_activity, _, ^id, :interrupted}, 15_000
    assert %{last_result: "stopped", failure: "owner_stop"} = detail(ctx, id)
  end

  test "a CLI that never answers its opening handshake fails the turn at a bound", ctx do
    receipt = start(ctx, "claude", [{:read, "opened"}, {:read, "rest"}])
    id = receipt.task_id
    s = ctx.s
    assert [{live, _}] = Registry.lookup(s.opts[:active], {s.home, s.executor_id, s.owner, id})
    %{handshake: token} = :sys.get_state(live)
    send(live, {:handshake, token})
    assert_receive {:coding_activity, _, ^id, :failed}, 15_000
    assert %{last_result: "failed", failure: "handshake_timeout"} = detail(ctx, id)
  end

  test "a steer before the native turn starts, or to an agent that takes none, is refused" do
    s = %{
      r: %{turn_id: "turn"},
      c: %{agent: "codex"},
      steer: true,
      stopping: false,
      outcome: nil,
      bound: true,
      started: false,
      cards: %{}
    }

    steer = %{"type" => "coding_steer", "text" => "early", "expected_rev" => 1}

    assert {:reply, {:error, :steering_unavailable}, ^s} =
             Live.handle_call({:control, "actor", "turn", steer}, {self(), make_ref()}, s)

    fixed = %{s | steer: false, started: true}

    assert {:reply, {:error, :steering_unavailable}, ^fixed} =
             Live.handle_call({:control, "actor", "turn", steer}, {self(), make_ref()}, fixed)
  end
end
