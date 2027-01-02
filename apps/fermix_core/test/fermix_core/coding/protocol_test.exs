defmodule FermixCore.Coding.ProtocolTest do
  use ExUnit.Case, async: true

  alias FermixCoding.Claude.Approvals
  alias FermixCoding.Codex.Plan
  alias FermixCore.Coding.Executor.Decision
  alias FermixCore.Coding.Executor.Options
  alias FermixCore.Coding.Executor.Rename
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Home.Route
  alias FermixCore.Coding.Protocol
  alias FermixCore.Computers.Capabilities.Coding
  alias FermixCore.Computers.Outcome

  @start %{
    "type" => "coding_turn",
    "coding_v" => 2,
    "intent" => "start",
    "executor_id" => "studio_02",
    "binding_revision" => 4,
    "request_id" => "request_15",
    "action_window" => "w8",
    "expected_rev" => 0,
    "agent" => "codex",
    "folder_id" => "checkout",
    "project_id" => "t21",
    "text" => "Run the tests."
  }

  test "the request types are the contract's, and a list naming another type is refused" do
    types = Protocol.types()
    assert "coding_turn" in types and "coding_inbox" in types
    assert types == types |> Enum.uniq() |> Enum.sort()
    assert Protocol.subset!(~w(coding_list coding_turn)) == ~w(coding_list coding_turn)

    assert_raise ArgumentError, ~r/coding_lsit/, fn ->
      Protocol.subset!(~w(coding_list coding_lsit))
    end
  end

  test "a turn settles with one of four outcomes, each announced as its own status" do
    assert Protocol.outcomes() == ~w(completed failed interrupted unknown)

    assert Protocol.outcome_statuses() == %{
             "completed" => :completed,
             "failed" => :failed,
             "interrupted" => :interrupted,
             "unknown" => :unknown
           }
  end

  test "pure discovery and evidence reads do not enter the linked change journal" do
    for read <- ~w(files preview blob details options decision spec_files spec_read configuration
                    destination projects notice inbox list history
                    live folders children changes) do
      op = Coding.operation("coding_" <> read)
      assert op == "read", read
      refute Coding.recorded?(op, %{})
    end

    for write <- ~w(turn answer cancel dictation_chunk grant project_create project_recaps) do
      assert Coding.effect?(Coding.operation("coding_" <> write))
    end
  end

  test "every code a coding_error carries has a sentence of its own" do
    generic = Protocol.error("r", :operation_failed).message
    codes = Protocol.error_codes()

    messages =
      for code <- codes do
        frame = Protocol.error("r", String.to_atom(code))
        assert frame.code == code
        assert code == "operation_failed" or frame.message != generic, code
        frame.message
      end

    assert length(Enum.uniq(messages)) == length(codes)

    for code <-
          ~w(no_commit invalid_offset folder_unreadable busy invalid_cursor stale_notice
             notice_unavailable) do
      assert code in codes, code
    end
  end

  test "a reason with no sentence goes out as operation_failed and the log names it" do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{code: "operation_failed"} = Protocol.error("r", :reason_with_no_sentence)
        assert %{code: "operation_failed"} = Protocol.error("r", {:linked, "linked_with_none"})
      end)

    assert log =~ "reason_with_no_sentence" and log =~ "linked_with_none"
  end

  test "a run's record keeps one word for why Code refused it, which has the same sentence" do
    for {reason, word} <- [
          {:unattended_unavailable, "unattended_unavailable"},
          {:binding_mismatch, "binding_mismatch"},
          {{:stale_revision, 7}, "stale_revision"},
          {{:store_unavailable, :not_running}, "store_unavailable"},
          {{:store_unavailable, :timeout}, "outcome_unknown"}
        ] do
      assert Protocol.refusal_word(reason) == word
      assert Protocol.refusal(word) == Protocol.refusal(reason)
    end

    assert Protocol.refusal("a word of another's") == nil
  end

  # A chat and a job have no screen of Code's to go by, and no computer that they selected.
  test "what a run is told in other words than an app is a sentence of its own, by what it met" do
    another = "belongs to another project than the one this run was started on"
    opened = "opened a different session"

    for {word, app, refused, failed} <- [
          {"binding_mismatch", opened, another, opened},
          {"invalid_field", "Update Fermix and the app", "may be too long", "may be too long"},
          {"resume_not_owned", "Continue it where it started", "taken over in", "taken over in"},
          {"start_failed", "the execution computer", "Check its CLI.", "Check its CLI."}
        ] do
      assert Protocol.error("r", String.to_existing_atom(word)).message =~ app
      assert Protocol.refusal(word) =~ refused
      assert Protocol.run_failure(word) =~ failed
      refute Protocol.refusal(word) =~ app
    end

    assert Protocol.run_failure("a word of another's") == nil
    assert Protocol.run_failure(nil) == nil
  end

  test "a timed-out writer cannot be reported as a definite rejection or a sign-in problem" do
    assert Protocol.uncertain?({:store_unavailable, :timeout})
    assert Protocol.error("r", {:store_unavailable, :timeout}).code == "outcome_unknown"
    assert Protocol.error("r", {:store_unavailable, :not_running}).code == "store_unavailable"
    assert Protocol.error("r", {:store_unavailable, "secret path"}).code == "store_unavailable"
    refute inspect(Protocol.error("r", {:store_unavailable, "secret path"})) =~ "secret path"
    assert Protocol.uncertain?({:linked, "outcome_unknown"})
    refute Protocol.uncertain?({:linked, "executor_busy"})
  end

  test "a linked timeout distinguishes reads from effects and preserves an explicit busy refusal" do
    timeout = %Outcome{status: :timed_out, computer: "computer"}
    assert {:error, :outcome_unknown} = invoke(timeout, "coding_turn")
    assert {:error, :executor_timeout} = invoke(timeout, "coding_history")
    busy = %{timeout | status: :refused, refusal: :busy}
    assert {:error, :executor_busy} = invoke(busy, "coding_turn")
    assert {:error, :link_denied} = invoke(%{busy | refusal: :off}, "coding_history")

    assert {:error, :executor_unavailable} =
             invoke(%{busy | computer: "wrong", refusal: :off}, "coding_history")
  end

  defp invoke(result, op) do
    call = fn _, _, _, _, _, _ -> {:error, result} end

    scope = %{
      peer: %{device_id: "computer"},
      actor: "owner",
      stream: "connection",
      client: :phone,
      epoch: 1,
      home: "home",
      device: "phone",
      opts: [invoke: call]
    }

    Route.call(scope, %{"type" => op})
  end

  test "a linked request names the connection whose tail it reads, and one naming none is refused" do
    test = self()

    call = fn _, _, op, args, _, _ ->
      send(test, {:sent, op, args})
      {:ok, %Outcome{status: :ok, computer: "computer", result: %{"result" => %{}}}}
    end

    scope = %{
      peer: %{device_id: "computer"},
      actor: "owner",
      stream: "connection",
      client: :phone,
      epoch: 1,
      home: "home",
      device: "phone",
      opts: [invoke: call]
    }

    req = %{
      "type" => "coding_live",
      "coding_v" => 2,
      "request_id" => "r",
      "executor_id" => "lab",
      "binding_revision" => 1,
      "task_id" => "t1",
      "after_seq" => 0
    }

    assert {:ok, %{}} = Route.call(scope, req)
    assert_received {:sent, "read", %{"stream" => "connection"} = args}
    assert :ok = Coding.validate("read", args)
    assert {:error, _} = Coding.validate("read", Map.delete(args, "stream"))
    assert {:error, _} = Coding.validate("read", %{args | "stream" => ""})
  end

  # A linked computer stops a request at its deadline. A rename runs the
  # coding CLI there (`Executor.Rename`), so its deadline covers that run;
  # any other change keeps the default (`Computers.Invocation`).
  test "a rename on a linked computer is given the deadline its CLI's run needs" do
    test = self()

    call = fn _, _, op, _, _, opts ->
      send(test, {:sent, op, opts[:deadline_ms]})
      {:ok, %Outcome{status: :ok, computer: "computer", result: %{"result" => %{}}}}
    end

    scope = %{
      peer: %{device_id: "computer"},
      actor: "owner",
      stream: "connection",
      client: :phone,
      epoch: 1,
      home: "home",
      device: "phone",
      opts: [invoke: call]
    }

    update = %{
      "type" => "coding_update",
      "coding_v" => 2,
      "request_id" => "r",
      "executor_id" => "lab",
      "binding_revision" => 1,
      "task_id" => "t1",
      "expected_rev" => 3
    }

    assert {:ok, %{}} = Route.call(scope, Map.put(update, "title", "Plum count"))
    assert_received {:sent, "change", deadline}
    assert deadline == Rename.deadline_ms() and deadline > 30_000

    assert {:ok, %{}} = Route.call(scope, Map.put(update, "pinned", true))
    assert_received {:sent, "change", 30_000}

    # Codex may take 30 s for its account and as long for its models, so a
    # request that may ask it is given the time for both.
    for {type, op} <- [
          {"coding_options", "read"},
          {"coding_commands", "read"},
          {"coding_rewind", "read"},
          {"coding_goal", "change"},
          {"coding_turn", "start"},
          {"coding_continue", "change"},
          {"coding_check", "change"},
          {"coding_refresh", "change"},
          {"coding_permission", "change"}
        ] do
      assert {:ok, %{}} = Route.call(scope, Map.put(update, "type", type))
      assert_received {:sent, ^op, deadline}
      assert deadline == Options.deadline_ms() and deadline > 30_000
    end
  end

  test "an unavailable executor has actionable copy distinct from an offline computer" do
    %{code: "executor_unavailable", message: message} =
      Protocol.error("query", :executor_unavailable)

    refute message == Protocol.error("query", :operation_failed).message
    refute message == Protocol.error("query", :executor_offline).message
  end

  test "owner stops, vendor failures and unconfirmed exits have distinct recovery advice" do
    messages =
      Enum.map(
        ~w(owner_stop signed_out quota rate_limited forbidden sandbox_unavailable worker_lost native_error),
        &Protocol.failure_message/1
      )

    assert Enum.all?(messages, &(is_binary(&1) and byte_size(&1) > 8))
    assert length(Enum.uniq(messages)) == length(messages)
    # Only a word failure/1 gave has a sentence: anything else is refused, never echoed.
    assert_raise FunctionClauseError, fn -> Protocol.failure_message("unknown /private/home") end
    assert Protocol.failure_message(nil) == nil
  end

  test "every way the worker can end a turn without a result has its own sentence" do
    results = [
      {:ok, %{exit: 1, truncated?: false}},
      {:ok, %{exit: nil, truncated?: true}},
      {:error, {:subscriber_stalled, 2_097_300}},
      {:error, {:cleanup_unconfirmed, :process_group}},
      {:error, :input_stalled},
      {:error, :port_closed},
      {:error, :invalid_input},
      {:error, :worker_lost},
      {:error, :transport_timeout},
      {:error, {:timeout, 600_000}}
    ]

    exits =
      for word <- ~w(cancelled cli_unavailable input_stalled port_closed invalid_input
                     launch_failed invalid_launch start_failed unsupported_platform),
          do: FermixCoding.Wire.exit_result(%{"error" => word})

    generic = Protocol.failure_message("native_error")

    for result <- results ++ exits do
      refute Protocol.failure_message(FermixCoding.Wire.reason(result)) == generic,
             "no sentence for #{inspect(result)}"
    end
  end

  test "every word a turn's failure can be has a sentence of its own" do
    generic = Protocol.failure_message("native_error")
    worded = Protocol.failures() -- ["native_error"]
    assert Enum.reject(worded, &(Protocol.failure_message(&1) != generic)) == []
    assert Enum.all?(Protocol.failures(), &(&1 in Protocol.error_codes()))
    assert Protocol.account_failures() -- Protocol.failures() == []
    assert Protocol.limit_failures() -- Protocol.failures() == []
  end

  test "a turn's reason outside the contract's words is operation_failed, and the log names it" do
    for word <- Protocol.failures(), do: assert(Protocol.failure(word) == word)
    assert Protocol.failure(nil) == nil

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert Protocol.failure("backpressure") == "operation_failed"
      end)

    assert log =~ "backpressure"
  end

  test "a CLI that never opens its session says so on the turn" do
    generic = Protocol.failure_message("native_error")

    for reason <- ~w(handshake_timeout open_failed) do
      refute Protocol.failure_message(reason) == generic, "no sentence for #{reason}"
    end
  end

  test "a folder no grant can cover says so rather than failing generically" do
    message = Protocol.error("r", :folder_unavailable).message
    refute message == Protocol.error("r", :operation_failed).message
    refute message == Protocol.error("r", :access_required).message
  end

  test "access held through an enclosing folder says where to remove it" do
    message = Protocol.error("r", :access_inherited).message
    refute message == Protocol.error("r", :operation_failed).message
  end

  test "missing native history offers a recovery specific to that gap" do
    refute Protocol.error("r", :history_unavailable).message ==
             Protocol.error("r", :operation_failed).message

    refute Protocol.error("r", :partial_history).message ==
             Protocol.error("r", :operation_failed).message
  end

  test "the projected line limit includes escaped text, the envelope and newline" do
    frame = %{
      type: "coding_result",
      request_id: "r",
      result: %{text: String.duplicate("\n", 524_250)}
    }

    assert {:ok, line} = Protocol.encode_event(frame)
    assert byte_size(line) == 1_048_576 and String.ends_with?(line, "\n")
    assert Jason.decode!(line)["coding_v"] == 2

    assert {:error, :frame_too_large} =
             Protocol.encode_event(put_in(frame.result.text, String.duplicate("\n", 524_251)))
  end

  test "a restricted session grants its own folder and opens the same task without browsing" do
    path = Application.app_dir(:fermix_core, "priv/companion/fixtures/coding_session.jsonl")
    frames = File.stream!(path) |> Enum.map(&Jason.decode!/1)

    [list, page, grant, reply, open] =
      frames |> Enum.drop_while(&(&1["request_id"] != "r4")) |> Enum.take(5)

    assert [list["type"], grant["type"], open["type"]] == ~w(coding_list coding_grant coding_open)
    assert [row] = page["result"]["rows"]
    assert row["folder_name"] == "Client work"
    assert row["allowed_actions"] == ~w(grant forget)
    assert grant["expected_rev"] == row["folder_revision"]
    assert grant["folder_id"] == row["folder_id"]
    assert reply["result"]["approved"] == true
    assert reply["result"]["name"] == row["folder_name"]
    assert reply["result"]["folder_id"] == row["folder_id"]
    assert reply["result"]["folder_revision"] == grant["expected_rev"] + 1
    assert open["task_id"] == row["task_id"]

    for req <- [list, grant, open] do
      assert :ok = Protocol.validate(req)
      assert req["executor_id"] == page["result"]["executor_id"]
      refute Map.has_key?(req, "folder_name")
    end
  end

  test "a folder allowed ends the list's cursor under a request on its way" do
    path = Application.app_dir(:fermix_core, "priv/companion/fixtures/coding_grant.jsonl")
    frames = File.stream!(path) |> Enum.map(&Jason.decode!/1)
    [list, page, grant, changes, told, reply, open, stale, again, fresh] = frames
    for req <- [list, grant, changes, open, again], do: assert(:ok = Protocol.validate(req))
    assert [%{"allowed_actions" => ~w(grant forget)} = locked] = page["result"]["rows"]
    assert grant["folder_id"] == locked["folder_id"]
    assert grant["expected_rev"] == locked["folder_revision"]
    assert changes["cursor"] == page["result"]["change_cursor"]
    assert told["type"] == "coding_changed" and told["resync"]
    assert reply["request_id"] == grant["request_id"] and reply["result"]["approved"]
    assert open["task_id"] == locked["task_id"] and open["history"]
    assert stale["code"] == "stale_page" and stale["request_id"] == changes["request_id"]
    assert [row] = fresh["result"]["rows"]
    assert fresh["request_id"] == again["request_id"]
    assert row["task_id"] == locked["task_id"] and row["revision"] == locked["revision"]
    refute row["restricted"] or "grant" in row["allowed_actions"]
    refute fresh["result"]["change_cursor"] == changes["cursor"]
  end

  # The plan cards of the fixture in turn: Claude Code's, then Codex's.
  defp plan_cards do
    path = Application.app_dir(:fermix_core, "priv/companion/fixtures/coding_plan.jsonl")

    frames = path |> File.stream!() |> Enum.map(&Jason.decode!/1) |> Enum.chunk_every(2)

    for [%{"type" => "coding_decision"} = fetch, reply] <- frames do
      assert :ok = Protocol.validate(fetch)
      shown = reply["result"]
      assert reply["request_id"] == fetch["request_id"]
      assert Map.take(shown, ~w(decision_id task_id)) == Map.take(fetch, ~w(decision_id task_id))
      shown
    end
  end

  # What an app is shown of `card`, which a driver sent, under the fixture's own IDs.
  defp plan_shown(card, shown) do
    run = %{thread_id: "thread", turn_id: shown["turn_id"], task_id: shown["task_id"]}
    assert {:ok, %{view: view}} = Decision.issue(card, run, "worker")
    ids = Enum.map(shown["choices"], & &1["id"])
    choices = Enum.zip_with(view.choices, ids, &%{&1 | id: &2})
    made = %{view | decision_id: shown["decision_id"], digest: shown["digest"], choices: choices}
    Jason.decode!(Jason.encode!(made))
  end

  test "a plan to approve reads as the plan Claude sent, with what a yes can go on in" do
    [shown, _codex] = plan_cards()

    call = %{
      "subtype" => "can_use_tool",
      "tool_name" => "ExitPlanMode",
      "tool_use_id" => shown["item_id"],
      "input" => %{"plan" => shown["detail"]}
    }

    native = %{"request_id" => "req", "request" => call}

    session = %{pending: %{}, dir: "/orchard", home: nil, helper_calls: %{}, agents: %{}}
    session = Map.put(session, :after_plan, ~w(acceptEdits auto))
    assert {:ok, _, [{:event, card}]} = Approvals.receive_request(session, native)
    assert plan_shown(card, shown) == shown
  end

  test "a no to a plan can say why, in words of at most 4,000 bytes" do
    path = Application.app_dir(:fermix_core, "priv/companion/fixtures/coding_plan.jsonl")
    frames = path |> File.stream!() |> Enum.map(&Jason.decode!/1)
    assert [answer] = Enum.filter(frames, &(&1["type"] == "coding_answer"))
    assert :ok = Protocol.validate(answer)
    [claude, _codex] = plan_cards()
    assert [%{"id" => id}] = Enum.filter(claude["choices"], & &1["reason"])
    assert answer["choice_id"] == id and answer["decision_id"] == claude["decision_id"]
    assert %{"result" => %{"accepted" => true}} = List.last(frames)

    why = &Protocol.validate(%{answer | "reason" => &1})
    assert why.(String.duplicate("é", 2_000)) == :ok

    for odd <- [String.duplicate("a", 4_001), "", " \n", <<255>>, "a" <> <<0>>, 7, nil],
        do: assert(why.(odd) == {:error, :invalid_field})
  end

  test "a plan that a Codex turn ended with reads as one of Claude's, to approve or keep on" do
    [claude, shown] = plan_cards()

    session = %{
      pending: %{},
      plan: %{id: shown["item_id"], text: shown["detail"]},
      stage: :running
    }

    assert {:ok, %{stage: :planned}, [{:event, card}]} = Plan.ask(session)
    assert plan_shown(card, shown) == shown
    assert Map.take(shown, ~w(kind title)) == Map.take(claude, ~w(kind title))
  end

  test "a queued Stop has a stable receipt and a separate terminal result" do
    path = Application.app_dir(:fermix_core, "priv/companion/fixtures/coding_stop.jsonl")
    [stop, pending, query, outcome] = File.stream!(path) |> Enum.map(&Jason.decode!/1)
    assert :ok = Protocol.validate(stop)
    assert :ok = Protocol.validate(query)
    assert stop["request_id"] == query["original_request_id"]
    assert pending["result"]["status"] == "stop_pending"
    assert outcome["result"]["status"] == "stopped"

    for key <- ~w(task_id turn_id executor_id) do
      assert stop[key] == pending["result"][key]
      assert stop[key] == outcome["result"][key]
    end
  end

  # The app is on the owner's Mac and Codex on the server.
  test "the sign-in exchange catches the browser's answer and hands over the right one" do
    path = Application.app_dir(:fermix_core, "priv/companion/fixtures/coding_sign_in.jsonl")
    [_client, hello | frames] = File.stream!(path) |> Enum.map(&Jason.decode!/1)
    [begin, begun, status, page, other, refused, answer, received, again, ready] = frames
    requests = [begin, status, other, answer, again]
    for req <- requests, do: assert(:ok = Protocol.validate(req), req["type"])

    assert [server] = Enum.reject(hello["targets"], & &1["this_computer"])
    assert server["executor_id"] == begin["executor_id"]
    assert begun["result"]["callback"] == "app"
    for req <- tl(requests), do: assert(req["login_id"] == begun["result"]["login_id"])
    for req <- [other, answer], do: assert(req["expected_rev"] == begun["result"]["revision"])

    %{"state" => state} =
      page["result"]["url"] |> URI.parse() |> Map.get(:query) |> URI.decode_query()

    assert URI.decode_query(answer["query"])["state"] == state
    refute String.starts_with?(URI.decode_query(other["query"])["state"], state)
    assert refused["message"] == Protocol.error(nil, :login_mismatch).message
    assert refused["code"] == "login_mismatch"
    assert received["result"] == %{"received" => true}
    assert ready["result"]["ready"]
  end

  test "the notice exchange tells a display from a read, and each change goes on from the last" do
    path = Application.app_dir(:fermix_core, "priv/companion/fixtures/coding_notices.jsonl")
    frames = File.stream!(path) |> Enum.map(&Jason.decode!/1)
    requests = for %{"request_id" => _} = f <- frames, not is_map_key(f, "result"), do: f
    replies = for %{"result" => result} = f <- frames, into: %{}, do: {f["request_id"], result}
    [event] = for %{"type" => "coding_notice", "revision" => _} = f <- frames, do: f
    [ended, seen] = for %{"type" => "coding_inbox_changed"} = f <- frames, do: f

    assert hd(frames)["notices_v"] == 1
    for req <- requests, do: assert(:ok = Protocol.validate(req), req["type"])
    [_page, display, fetch, read, later] = requests
    assert [display["notice_id"], fetch["notice_id"]] == List.duplicate(event["notice_id"], 2)
    assert display["expected_rev"] == event["revision"]
    assert {:error, :invalid_revision} = Protocol.validate(%{display | "expected_rev" => 0})
    assert replies["present"]["presented"]
    assert [%{"unread" => 1, "task_id" => id}] = ended["entries"]
    assert read["through"] == ended["notice_cursor"] and read["task_id"] == id
    assert seen["removed"] == [id]
    assert ended["from_cursor"] == replies["inbox"]["notice_cursor"]
    assert seen["from_cursor"] == ended["notice_cursor"]
    assert later["after"] == seen["notice_cursor"]
  end

  test "every advertised operation has a validated example and a closed schema" do
    dir = Application.app_dir(:fermix_core, "priv/companion")
    schema = dir |> Path.join("coding.schema.json") |> File.read!() |> Jason.decode!()

    examples =
      dir
      |> Path.join("fixtures/coding_requests.jsonl")
      |> File.read!()
      |> String.split("\n", trim: true)

    assert length(examples) == length(schema["oneOf"])

    for line <- examples do
      request = Jason.decode!(line)
      assert [] == FermixTestSupport.WireSchema.errors(request, schema, schema)

      refute [] ==
               FermixTestSupport.WireSchema.errors(
                 Map.put(request, "actor", "guest"),
                 schema,
                 schema
               )

      assert :ok = Protocol.validate(request)
      assert {:error, :unknown_field} = Protocol.validate(Map.put(request, "actor", "guest"))
    end
  end

  test "the shipped protocol can serve an owner without enabling automated delegation" do
    assert Protocol.available?(enabled?: fn -> true end)
    refute Protocol.available?(enabled?: fn -> false end)
  end

  test "the owner discovery exchange validates at the companion hello boundary" do
    dir = Application.app_dir(:fermix_core, "priv/companion")
    schema = dir |> Path.join("protocol.schema.json") |> File.read!() |> Jason.decode!()

    entries =
      dir
      |> Path.join("fixtures/coding_capability.jsonl")
      |> File.stream!()
      |> Enum.map(&Jason.decode!/1)

    [client, server] = entries
    assert Protocol.offered?(client["caps"], :companion, client["protocol_version"])
    assert client["caps"] == server["caps"]

    for frame <- entries do
      assert [] ==
               FermixTestSupport.WireSchema.errors(frame, schema["$defs"][frame["type"]], schema)
    end
  end

  test "an app's word that it can start a session of any harness is offered, echoed and repeated" do
    dir = Application.app_dir(:fermix_core, "priv/companion")
    schema = dir |> Path.join("protocol.schema.json") |> File.read!() |> Jason.decode!()
    path = Path.join(dir, "fixtures/coding_harnesses.jsonl")
    frames = path |> File.stream!() |> Enum.map(&Jason.decode!/1)
    errors = &FermixTestSupport.WireSchema.errors(&1, schema["$defs"][&1["type"]], schema)

    assert [client, server, code, %{"type" => "coding_hello"}] = frames
    assert %{"coding" => %{"agents_v" => 1}} = client["caps"]
    assert server["caps"] == client["caps"]
    assert %{"scope" => "code", "agents_v" => 1} = code
    for frame <- [client, server, code], do: assert(errors.(frame) == [])
    refute errors.(%{code | "agents_v" => 2}) == []

    for frame <- [client, server],
        do: refute(errors.(put_in(frame, ["caps", "coding", "agents_v"], 2)) == [])
  end

  test "an app's word that it draws what is left of a plan is offered, echoed and repeated" do
    dir = Application.app_dir(:fermix_core, "priv/companion")
    schema = dir |> Path.join("protocol.schema.json") |> File.read!() |> Jason.decode!()
    path = Path.join(dir, "fixtures/coding_usage.jsonl")
    errors = &FermixTestSupport.WireSchema.errors(&1, schema["$defs"][&1["type"]], schema)

    assert [client, server, code] = path |> File.stream!() |> Enum.map(&Jason.decode!/1)
    assert %{"coding" => %{"usage_v" => 1}} = client["caps"]
    assert server["caps"] == client["caps"]
    assert %{"scope" => "code", "usage_v" => 1} = code
    for frame <- [client, server, code], do: assert(errors.(frame) == [])
    refute errors.(%{code | "usage_v" => 2}) == []

    for frame <- [client, server],
        do: refute(errors.(put_in(frame, ["caps", "coding", "usage_v"], 2)) == [])
  end

  test "an app's word that it draws fast mode is offered, echoed and repeated" do
    dir = Application.app_dir(:fermix_core, "priv/companion")
    schema = dir |> Path.join("protocol.schema.json") |> File.read!() |> Jason.decode!()
    path = Path.join(dir, "fixtures/coding_fast.jsonl")
    errors = &FermixTestSupport.WireSchema.errors(&1, schema["$defs"][&1["type"]], schema)

    assert [client, server, code | exchange] =
             path |> File.stream!() |> Enum.map(&Jason.decode!/1)

    assert %{"coding" => %{"fast_v" => 1}} = client["caps"]
    assert server["caps"] == client["caps"]
    assert %{"scope" => "code", "fast_v" => 1} = code
    for frame <- [client, server, code], do: assert(errors.(frame) == [])
    refute errors.(%{code | "fast_v" => 2}) == []

    for frame <- [client, server],
        do: refute(errors.(put_in(frame, ["caps", "coding", "fast_v"], 2)) == [])

    # The switch is of the row, a Send names it, and one on the other row is refused.
    assert [menu, %{"result" => view}, off, %{"result" => _}, older, refused] = exchange
    for request <- [menu, off, older], do: assert(:ok = Protocol.validate(request))
    assert [%{"id" => quick, "fast" => %{"note" => _}}, %{"id" => plain} = row] = view["models"]
    refute is_map_key(row, "fast")
    assert view["fast"] == true
    assert %{"model_id" => ^quick, "fast" => false} = off
    assert %{"model_id" => ^plain, "fast" => true} = older
    said = Protocol.error(older["request_id"], :fast_unavailable)

    assert Map.take(refused, ~w(type code message request_id)) ==
             Jason.decode!(Jason.encode!(said))
  end

  test "an app's word that it can have a session compressed is offered, echoed and repeated" do
    dir = Application.app_dir(:fermix_core, "priv/companion")
    schema = dir |> Path.join("protocol.schema.json") |> File.read!() |> Jason.decode!()
    path = Path.join(dir, "fixtures/coding_compact.jsonl")
    errors = &FermixTestSupport.WireSchema.errors(&1, schema["$defs"][&1["type"]], schema)

    assert [client, server, code, hello | exchange] =
             path |> File.stream!() |> Enum.map(&Jason.decode!/1)

    assert %{"coding" => %{"compact_v" => 1}} = client["caps"]
    assert server["caps"] == client["caps"]
    assert %{"scope" => "code", "compact_v" => 1} = code
    for frame <- [client, server, code], do: assert(errors.(frame) == [])
    refute errors.(%{code | "compact_v" => 2}) == []

    for frame <- [client, server],
        do: refute(errors.(put_in(frame, ["caps", "coding", "compact_v"], 2)) == [])

    # Each harness's entry and each row say what the engine's own modules do.
    assert %{"targets" => [%{"agents" => agents}]} = hello

    for %{"vendor" => name} = agent <- agents, name != "paper" do
      assert agent["compact"] == %{"words" => Harnesses.compact(name).words}
    end

    refute is_map_key(List.last(agents), "compact")
    assert [_list, %{"result" => %{"rows" => rows}} | turns] = exchange
    offered = for row <- rows, "compact" in row["allowed_actions"], do: row["agent"]
    assert offered == ~w(claude codex)

    asked = for %{"type" => "coding_turn"} = turn <- turns, do: turn
    assert [_words, _again, _keep, _plain, _paper] = asked
    for turn <- asked, do: assert(:ok = Protocol.validate(turn))
    refused = for %{"type" => "coding_error"} = error <- turns, do: Map.delete(error, "coding_v")

    assert refused == [
             json(Protocol.error("keep", :unknown_field)),
             json(Protocol.error("paper", :unsupported_operation))
           ]

    shown = for %{"result" => %{"items" => items}} <- turns, do: Enum.map(items, & &1["kind"])
    assert shown == [["compaction"], ["compaction"]]

    # One that did not shorten the session failed, with the harness's own words for why.
    assert [[unmade, made]] = for(%{"result" => %{"turns" => kept}} <- turns, do: kept)
    assert %{"intent" => "compact", "status" => "failed", "failure" => why} = unmade
    assert unmade["failure_message"] == Protocol.failure_message(why)
    assert is_binary(unmade["vendor_message"])
    said = ~w(intent status failure vendor_message)
    assert Enum.map(said, &made[&1]) == ["compact", "completed", nil, nil]
  end

  test "an app's word that it offers commands and skills is offered, echoed and repeated" do
    dir = Application.app_dir(:fermix_core, "priv/companion")
    schema = dir |> Path.join("protocol.schema.json") |> File.read!() |> Jason.decode!()
    path = Path.join(dir, "fixtures/coding_commands.jsonl")
    errors = &FermixTestSupport.WireSchema.errors(&1, schema["$defs"][&1["type"]], schema)

    assert [client, server, code, hello | exchange] =
             path |> File.stream!() |> Enum.map(&Jason.decode!/1)

    assert %{"coding" => %{"commands_v" => 1}} = client["caps"]
    assert server["caps"] == client["caps"]
    assert %{"scope" => "code", "commands_v" => 1} = code
    for frame <- [client, server, code], do: assert(errors.(frame) == [])
    refute errors.(%{code | "commands_v" => 2}) == []

    for frame <- [client, server],
        do: refute(errors.(put_in(frame, ["caps", "coding", "commands_v"], 2)) == [])

    # Each harness's entry says what the engine's own module does.
    assert %{"targets" => [%{"agents" => agents}]} = hello

    for %{"vendor" => name} = agent <- agents,
        name != "paper",
        do: assert(agent["commands"] == Harnesses.can?(name, :command))

    refute is_map_key(List.last(agents), "commands")

    # A Send names one that the list had, and its words start as the entry says.
    asked = for %{"request_id" => id, "executor_id" => _} = ask <- exchange, do: {id, ask}
    for {_id, ask} <- asked, do: assert(:ok = Protocol.validate(ask))
    asked = Map.new(asked)
    lists = for %{"request_id" => id, "result" => %{"commands" => l}} <- exchange, do: {id, l}
    assert [{"skills", [orchard | _]}, {"menu", [_, count]}, {"again", left}] = lists
    assert asked["start"]["command_id"] == orchard["id"]
    assert asked["start"]["text"] =~ orchard["insert"]
    assert asked["words"]["command_id"] == count["id"]
    assert String.starts_with?(asked["words"]["text"], count["insert"])
    assert asked["gone"]["command_id"] not in Enum.map(left, & &1["id"])
    refused = for %{"type" => "coding_error"} = said <- exchange, do: Map.delete(said, "coding_v")

    assert refused == [
             json(Protocol.error("gone", :command_unavailable)),
             json(Protocol.error("paper", :unsupported_operation))
           ]
  end

  test "what one step left running is named to an app that says it can stop it, and is stopped" do
    dir = Application.app_dir(:fermix_core, "priv/companion")
    schema = dir |> Path.join("protocol.schema.json") |> File.read!() |> Jason.decode!()
    path = Path.join(dir, "fixtures/coding_stop_step.jsonl")
    errors = &FermixTestSupport.WireSchema.errors(&1, schema["$defs"][&1["type"]], schema)

    assert [client, server, code | exchange] =
             path |> File.stream!() |> Enum.map(&Jason.decode!/1)

    assert %{"coding" => %{"stop_step_v" => 1}} = client["caps"]
    assert server["caps"] == client["caps"]
    assert %{"scope" => "code", "stop_step_v" => 1} = code
    for frame <- [client, server, code], do: assert(errors.(frame) == [])
    refute errors.(%{code | "stop_step_v" => 2}) == []

    for frame <- [client, server],
        do: refute(errors.(put_in(frame, ["caps", "coding", "stop_step_v"], 2)) == [])

    views = for %{"result" => %{"items" => _} = view} <- exchange, do: view
    assert [%{"items" => [command, helper]}, %{"items" => []}, %{"items" => [ended]}] = views

    # The command's step is over and it runs on, until it is stopped; so is the helper then.
    assert Enum.map(views, & &1["stoppable"]) == [
             [command["item_id"], helper["item_id"]],
             [helper["item_id"]],
             nil
           ]

    assert %{"kind" => "command", "phase" => "final"} = command
    assert %{"kind" => "subagent", "phase" => "started"} = helper
    assert %{"phase" => "final", "status" => "stopped"} = ended
    assert ended["item_id"] == helper["item_id"]

    asked = for %{"type" => "coding_stop_step"} = stop <- exchange, do: stop
    for stop <- asked, do: assert(:ok = Protocol.validate(stop))
    assert Enum.map(asked, & &1["item_id"]) == ~w(item_41 item_42 item_42)

    assert json(Protocol.error("again", :step_not_stopped)) ==
             Map.delete(List.last(exchange), "coding_v")

    [stop | _] = asked

    for field <- ~w(item_id turn_id task_id expected_rev action_window),
        do: assert({:error, :missing_field} = Protocol.validate(Map.delete(stop, field)))

    for odd <- ["", 7, nil, "a b"],
        do: assert(Protocol.validate(%{stop | "item_id" => odd}) == {:error, :invalid_field})
  end

  test "an app's word that it can go back to an earlier message is offered, echoed and repeated" do
    dir = Application.app_dir(:fermix_core, "priv/companion")
    schema = dir |> Path.join("protocol.schema.json") |> File.read!() |> Jason.decode!()
    path = Path.join(dir, "fixtures/coding_rewind.jsonl")
    errors = &FermixTestSupport.WireSchema.errors(&1, schema["$defs"][&1["type"]], schema)

    assert [client, server, code, hello | exchange] =
             path |> File.stream!() |> Enum.map(&Jason.decode!/1)

    assert %{"coding" => %{"rewind_v" => 1}} = client["caps"]
    assert server["caps"] == client["caps"]
    assert %{"scope" => "code", "rewind_v" => 1} = code
    for frame <- [client, server, code], do: assert(errors.(frame) == [])
    refute errors.(%{code | "rewind_v" => 2}) == []

    for frame <- [client, server],
        do: refute(errors.(put_in(frame, ["caps", "coding", "rewind_v"], 2)) == [])

    # Each harness's entry says what the engine's own module does.
    assert %{"targets" => [%{"agents" => agents}]} = hello

    for %{"vendor" => name} = agent <- agents,
        name != "paper",
        do: assert(agent["rewind"] == json(Harnesses.rewind(name)))

    refute is_map_key(List.last(agents), "rewind")

    for %{"executor_id" => _, "binding_revision" => _} = ask <- exchange,
        do: assert(:ok = Protocol.validate(ask))

    # A session's files can be given back where its harness's entry says so.
    assert [_list, %{"result" => %{"rows" => rows}} | _turns] = exchange
    offered = for row <- rows, "restore_files" in row["allowed_actions"], do: row["agent"]
    assert offered == for(%{"rewind" => %{"files" => true}} = a <- agents, do: a["vendor"])

    # The message that took one back takes its place, so the same one is gone for the next.
    named =
      for %{"before_item_id" => item} = turn <- exchange, do: {turn["intent"], item}

    assert [
             {"continue", first},
             {"continue", far},
             {"fork", far},
             {"continue", first},
             {"continue", _paper},
             {"restore_files", later},
             {"restore_files", far}
           ] = named

    # Each was looked at before, and what a look found none of is not given back.
    looks = for %{"type" => "coding_rewind", "item_id" => item} <- exchange, do: item
    assert [^later, ^far, _codex] = looks
    found = for %{"result" => %{"conversation" => _, "files" => files}} <- exchange, do: files
    assert [%{"changed" => [_ | _]}, %{"unavailable" => true}, nil] = found
    assert %{"result" => %{"turns" => [none, given]}} = List.last(exchange)
    assert %{"status" => "failed", "failure" => "files_not_restored" = why} = none
    assert none["failure_message"] == Protocol.failure_message(why)
    assert is_binary(none["vendor_message"])
    assert %{"status" => "completed", "failure" => nil} = given
    for turn <- [none, given], do: assert(turn["intent"] == "restore_files")

    refused = for %{"type" => "coding_error"} = said <- exchange, do: Map.delete(said, "coding_v")

    assert refused == [
             json(Protocol.error("far", :rewind_copy_only)),
             json(Protocol.error("gone", :rewind_unavailable)),
             json(Protocol.error("paper", :unsupported_operation))
           ]
  end

  test "an app's word that it can give a session a goal is offered, echoed and repeated" do
    dir = Application.app_dir(:fermix_core, "priv/companion")
    schema = dir |> Path.join("protocol.schema.json") |> File.read!() |> Jason.decode!()
    path = Path.join(dir, "fixtures/coding_goal.jsonl")
    errors = &FermixTestSupport.WireSchema.errors(&1, schema["$defs"][&1["type"]], schema)

    assert [client, server, code, hello | exchange] =
             path |> File.stream!() |> Enum.map(&Jason.decode!/1)

    assert %{"coding" => %{"goal_v" => 1}} = client["caps"]
    assert server["caps"] == client["caps"]
    assert %{"scope" => "code", "goal_v" => 1} = code
    for frame <- [client, server, code], do: assert(errors.(frame) == [])
    refute errors.(%{code | "goal_v" => 2}) == []

    for frame <- [client, server],
        do: refute(errors.(put_in(frame, ["caps", "coding", "goal_v"], 2)) == [])

    # Each harness's entry says what the engine's own module does, and a session is offered what
    # its harness's entry has.
    assert %{"targets" => [%{"agents" => agents}]} = hello

    for %{"vendor" => name} = agent <- agents,
        name != "paper",
        do: assert(is_map_key(agent, "goal") == is_map(Harnesses.goal(name)))

    takes = for %{"goal" => true} = agent <- agents, do: agent["vendor"]
    assert [_list, %{"result" => %{"rows" => rows}} | _turns] = exchange
    assert for(row <- rows, "goal" in row["allowed_actions"], do: row["agent"]) == takes

    for %{"executor_id" => _, "binding_revision" => _} = ask <- exchange,
        do: assert(:ok = Protocol.validate(ask))

    # It is one turn over two of the harness's, and then stands at rest until its owner goes on.
    assert ["active", "active", "paused", "paused", "usage_limited", nil, nil] ==
             for(%{"result" => %{"goal" => goal}} <- exchange, do: goal && goal["state"])

    live = for %{"result" => %{"items" => [_ | _] = items}} <- exchange, item <- items, do: item
    assert [asked | replies] = live
    assert asked["kind"] == "user" and length(Enum.uniq_by(replies, & &1["turn_ref"])) == 2

    opened = for %{"result" => %{"goal" => %{}, "task_id" => _} = row} <- exchange, do: row
    for row <- opened, do: assert(["resume_goal", "clear_goal"] -- row["allowed_actions"] == [])
    assert [_paused, %{"failure" => "quota" = why, "failure_message" => said}] = opened
    assert said == Protocol.failure_message(why)
    refused = for %{"type" => "coding_error"} = said <- exchange, do: Map.delete(said, "coding_v")

    assert refused == [
             json(Protocol.error("plan", :invalid_permission)),
             json(Protocol.error("again", :goal_unavailable)),
             json(Protocol.error("none", :goal_unavailable)),
             json(Protocol.error("paper", :unsupported_operation))
           ]
  end

  test "an app's word that it shows a run's session that waits is offered, echoed and repeated" do
    dir = Application.app_dir(:fermix_core, "priv/companion")
    schema = dir |> Path.join("protocol.schema.json") |> File.read!() |> Jason.decode!()

    path = &Path.join(dir, "fixtures/" <> &1)
    frames = fn name -> name |> path.() |> File.stream!() |> Enum.map(&Jason.decode!/1) end
    errors = &FermixTestSupport.WireSchema.errors(&1, schema["$defs"][&1["type"]], schema)

    assert [client, server, code, silent, list, listed, open, refused] =
             frames.("coding_runs.jsonl")

    assert %{"coding" => %{"runs_v" => 1}} = client["caps"]
    assert server["caps"] == client["caps"]
    assert %{"scope" => "code", "runs_v" => 1} = code
    for frame <- [client, server, code, silent], do: assert(errors.(frame) == [])
    refute errors.(%{code | "runs_v" => 2}) == []

    for frame <- [client, server],
        do: refute(errors.(put_in(frame, ["caps", "coding", "runs_v"], 2)) == [])

    # An app that has not said it is told of that session as of any other in such a folder. Its
    # list is that of the one that has (`coding_replies.jsonl`), but for what can be done there.
    assert silent == Map.delete(code, "runs_v")
    for ask <- [list, open], do: assert(:ok = Protocol.validate(ask))
    told = Enum.find(frames.("coding_replies.jsonl"), &(&1["request_id"] == "r102"))["result"]
    assert %{"rows" => [%{"allowed_actions" => ~w(open cancel grant forget)} = waits, job]} = told
    waits = %{waits | "allowed_actions" => ~w(grant forget)}
    assert listed["result"] == %{told | "rows" => [waits, job]}
    assert open["task_id"] == waits["task_id"]
    assert refused == Map.put(json(Protocol.error("open", :access_required)), "coding_v", 2)
  end

  test "an app's word that it shows a session's further folders is offered, echoed and repeated" do
    dir = Application.app_dir(:fermix_core, "priv/companion")
    schema = dir |> Path.join("protocol.schema.json") |> File.read!() |> Jason.decode!()
    path = Path.join(dir, "fixtures/coding_folders.jsonl")
    errors = &FermixTestSupport.WireSchema.errors(&1, schema["$defs"][&1["type"]], schema)

    assert [client, server, code, hello | exchange] =
             path |> File.stream!() |> Enum.map(&Jason.decode!/1)

    assert %{"coding" => %{"folders_v" => 1}} = client["caps"]
    assert server["caps"] == client["caps"]
    assert %{"scope" => "code", "folders_v" => 1} = code
    for frame <- [client, server, code], do: assert(errors.(frame) == [])
    refute errors.(%{code | "folders_v" => 2}) == []

    for frame <- [client, server],
        do: refute(errors.(put_in(frame, ["caps", "coding", "folders_v"], 2)) == [])

    # Each harness's entry says what the engine's own module does.
    assert %{"targets" => [%{"agents" => agents}]} = hello

    for %{"vendor" => name} = agent <- agents,
        name != "paper",
        do: assert(agent["folders"] == json(Harnesses.extra_folders(name)))

    refute is_map_key(List.last(agents), "folders")

    # A Send names the whole list, none or one folder fewer, and a refusal says which it is about.
    for %{"executor_id" => _, "binding_revision" => _} = ask <- exchange,
        do: assert(:ok = Protocol.validate(ask))

    named = for %{"type" => "coding_turn"} = turn <- exchange, do: turn["extra_folders"]
    assert [[kept, gone], nil, [kept], [kept, barn], [], [kept]] = named
    shown = for %{"result" => %{"extra_folders" => rows}} <- exchange, do: rows
    assert [[%{"folder_id" => ^kept}, %{"folder_id" => ^gone}], [%{"approved" => false}]] = shown
    refused = for %{"type" => "coding_error"} = said <- exchange, do: Map.delete(said, "coding_v")

    assert refused == [
             json(Protocol.error("kept", {:extra_folder, :folder_unavailable, gone})),
             json(Protocol.error("closed", {:extra_folder, :access_required, barn})),
             json(Protocol.error("paper", :folders_unavailable))
           ]
  end

  # What it says is its own: it runs with what the session runs with.
  test "a turn that compresses its session takes words on what to keep, and no file" do
    turn = %{
      "coding_v" => Protocol.version(),
      "type" => "coding_turn",
      "intent" => "compact",
      "executor_id" => "studio_02",
      "binding_revision" => 1,
      "action_window" => "w1",
      "request_id" => "r1",
      "task_id" => "task_01",
      "expected_rev" => 3
    }

    longest = String.duplicate("é", 2_000)
    assert :ok = Protocol.validate(turn)
    assert :ok = Protocol.validate(Map.put(turn, "policy_revision", "p1"))
    assert :ok = Protocol.validate(Map.put(turn, "permission_id", "p1"))
    assert :ok = Protocol.validate(Map.put(turn, "text", longest))
    assert {:error, :invalid_field} = Protocol.validate(Map.put(turn, "text", longest <> "e"))

    for field <- ~w(task_id expected_rev),
        do: assert({:error, _} = Protocol.validate(Map.delete(turn, field)))

    for {field, value} <- [
          {"model_id", "m1"},
          {"effort_id", "e1"},
          {"ultracode", true},
          {"fast", true},
          {"attach_ids", ["a1"]},
          {"agent", "claude"},
          {"folder_id", "f1"}
        ],
        do: assert({:error, :unknown_field} = Protocol.validate(Map.put(turn, field, value)))

    # The bound is of this turn's words alone.
    message = %{turn | "intent" => "continue"}
    assert :ok = Protocol.validate(Map.put(message, "text", longest <> "e"))
  end

  # It is asked of the session as it is, and says nothing to the agent.
  test "a turn that gives files back names the message they are taken from, and nothing more" do
    path = Application.app_dir(:fermix_core, "priv/companion/fixtures/coding_requests.jsonl")
    requests = path |> File.stream!() |> Enum.map(&Jason.decode!/1)
    assert [turn] = for(%{"intent" => "restore_files"} = turn <- requests, do: turn)
    assert :ok = Protocol.validate(Map.put(turn, "permission_id", "p1"))

    for field <- ~w(task_id expected_rev before_item_id),
        do: assert({:error, _} = Protocol.validate(Map.delete(turn, field)))

    for {field, value} <- [
          {"text", "And the labels"},
          {"model_id", "m1"},
          {"effort_id", "e1"},
          {"ultracode", true},
          {"fast", true},
          {"attach_ids", ["a1"]},
          {"command_id", "c1"},
          {"extra_folders", []},
          {"agent", "claude"},
          {"folder_id", "f1"}
        ],
        do: assert({:error, :unknown_field} = Protocol.validate(Map.put(turn, field, value)))
  end

  defp json(value), do: value |> Jason.encode!() |> Jason.decode!()

  test "local and linked errors agree and never include a raw path or a vendor diagnostic" do
    local = Protocol.error("req", {:workspace_locked, "/home/someone/private"})
    linked = Protocol.error("req", {:linked, "workspace_locked"})
    assert local == linked
    assert local.code == "workspace_locked" and local.message =~ "checkout"
    refute inspect(local) =~ "private"
    # Following another app's turn has a sentence of its own, never operation_failed.
    unfollowed = Protocol.error("req", :no_live_external_turn)
    assert unfollowed.code == "no_live_external_turn" and unfollowed.message =~ "other app"
    assert %{code: "operation_failed"} = Protocol.error("req", {:linked, "private output"})
    assert %{code: "stale_revision", revision: 3} = Protocol.error("req", {:stale_revision, 3})
  end

  test "one explicit Code scope, never inferred from a chat or list channel" do
    caps = %{"coding" => %{"version" => 2}}
    assert Protocol.offered?(caps, :mobile, 3)
    assert Protocol.offered?(caps, :companion, 8)
    refute Protocol.offered?(%{}, :companion, 8)
    refute Protocol.offered?(caps, :companion, 7)
    refute Protocol.offered?(caps, :mobile, 2)
    refute Protocol.offered?(%{"coding" => %{"version" => 1}}, :mobile, 3)
  end

  test "validate the same operation on local and linked routes with stable replay identity" do
    assert :ok = Protocol.validate(@start)
    assert Protocol.digest(@start) == Protocol.digest(Jason.decode!(Jason.encode!(@start)))

    for {field, value} <- [
          {"text", "Other prompt"},
          {"executor_id", "new_mac"},
          {"project_id", "t20"}
        ] do
      refute Protocol.digest(@start) == Protocol.digest(Map.put(@start, field, value))
    end
  end

  test "reject forged authorities, paths, vendor arguments and malformed operations at entry" do
    for key <- ~w(actor role origin owner home epoch cwd approvalPolicy shell argv task_id token) do
      assert {:error, _} = Protocol.validate(Map.put(@start, key, "claimed"))
    end

    for field <-
          ~w(coding_v executor_id binding_revision agent folder_id request_id action_window expected_rev text intent) do
      assert {:error, _} = Protocol.validate(Map.delete(@start, field))
    end

    for {field, value} <- [
          {"type", "msg"},
          {"intent", "fork"},
          {"text", " "},
          {"coding_v", 1},
          {"agent", "unknown"},
          {"text", String.duplicate("x", 65_536)},
          {"expected_rev", -1},
          {"folder_id", "/tmp"}
        ] do
      assert {:error, _} = Protocol.validate(Map.put(@start, field, value))
    end
  end

  test "every turn that says what it runs with can name Ultracode and fast mode, on or off" do
    [start, build, continue, fork, compact | _] =
      :fermix_core
      |> Application.app_dir("priv/companion/fixtures/coding_requests.jsonl")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)
      |> Enum.filter(&(&1["type"] == "coding_turn"))

    for switch <- ~w(ultracode fast) do
      for turn <- [start, build, continue, fork], on <- [true, false] do
        assert :ok = Protocol.validate(Map.put(turn, switch, on))
      end

      for bad <- [nil, "on", 1] do
        assert {:error, :invalid_field} = Protocol.validate(Map.put(start, switch, bad))
      end

      assert {:error, :unknown_field} = Protocol.validate(Map.put(compact, switch, true))
      refute Protocol.digest(Map.put(start, switch, true)) == Protocol.digest(start)
    end
  end

  # The turns that send the agent a message. The others are a service to the session.
  @messages ~w(start build continue fork)

  test "every message can name the folders its session has beside its own, and a compress cannot" do
    path = Application.app_dir(:fermix_core, "priv/companion/fixtures/coding_requests.jsonl")
    requests = path |> File.stream!() |> Enum.map(&Jason.decode!/1)
    turns = for %{"type" => "coding_turn"} = turn <- requests, do: {turn["intent"], turn}
    assert [{"start", start}, {"build", _}, {"continue", _}, {"fork", _}, compact | _] = turns
    most = for n <- 1..32, do: "folder_#{n}"

    for {intent, turn} <- turns, intent in @messages, list <- [[], ["folder_01"], most] do
      assert :ok = Protocol.validate(Map.put(turn, "extra_folders", list))
      refute Protocol.digest(Map.put(turn, "extra_folders", list)) == Protocol.digest(turn)
    end

    for bad <- [nil, "folder_01", %{}, [1], ["/shelves"], [["folder_01"]], ["folder_33" | most]],
        do:
          assert(
            {:error, :invalid_field} = Protocol.validate(Map.put(start, "extra_folders", bad))
          )

    {"compact", compact} = compact

    assert {:error, :unknown_field} =
             Protocol.validate(Map.put(compact, "extra_folders", ["folder_01"]))
  end

  test "a message to a session or a copy of it can name the one it goes back to, and no other" do
    path = Application.app_dir(:fermix_core, "priv/companion/fixtures/coding_requests.jsonl")
    requests = path |> File.stream!() |> Enum.map(&Jason.decode!/1)
    turns = for %{"type" => "coding_turn"} = turn <- requests, do: {turn["intent"], turn}

    for {intent, turn} <- turns, named = Map.put(turn, "before_item_id", "item_31") do
      if intent in ~w(continue fork restore_files) do
        assert :ok = Protocol.validate(named)
        refute Protocol.digest(named) == Protocol.digest(turn)

        for bad <- [nil, "", "two words", %{}, String.duplicate("a", 129)],
            do:
              assert(
                {:error, :invalid_field} = Protocol.validate(%{named | "before_item_id" => bad})
              )
      else
        assert {:error, :unknown_field} = Protocol.validate(named), intent
      end
    end
  end

  # A copy is a session's own first turn and a build has its specification, so neither is one.
  test "a goal is the words of a new session's first message or of one's next, and nothing more" do
    path = Application.app_dir(:fermix_core, "priv/companion/fixtures/coding_requests.jsonl")
    requests = path |> File.stream!() |> Enum.map(&Jason.decode!/1)
    longest = String.duplicate("é", 2_000)

    for %{"type" => "coding_turn", "intent" => intent} = turn <- requests do
      goal = turn |> Map.put("goal", %{"token_limit" => nil}) |> Map.replace("text", longest)

      if intent in ~w(start continue) do
        assert :ok = Protocol.validate(goal)
        assert :ok = Protocol.validate(%{goal | "goal" => %{"token_limit" => 1}})
        assert :ok = Protocol.validate(Map.delete(%{goal | "text" => longest <> "e"}, "goal"))

        for odd <- [
              %{goal | "text" => longest <> "e"},
              %{goal | "goal" => %{"token_limit" => 0}},
              %{goal | "goal" => %{"token_limit" => "9"}},
              %{goal | "goal" => %{}},
              %{goal | "goal" => %{"token_limit" => 1, "origin" => "user"}},
              %{goal | "goal" => nil},
              Map.put(goal, "command_id", "command_01")
            ],
            do: assert({:error, :invalid_field} = Protocol.validate(odd), inspect(odd["goal"]))
      else
        assert {:error, :unknown_field} = Protocol.validate(goal), intent
      end
    end
  end

  test "a turn that goes on with a goal says nothing of its own, and a change of one what to do" do
    path = Application.app_dir(:fermix_core, "priv/companion/fixtures/coding_requests.jsonl")
    requests = path |> File.stream!() |> Enum.map(&Jason.decode!/1)
    assert [turn] = for(%{"intent" => "resume_goal"} = turn <- requests, do: turn)
    assert :ok = Protocol.validate(Map.put(turn, "permission_id", "p1"))

    for {field, value} <- [
          {"text", "And the labels"},
          {"model_id", "m1"},
          {"effort_id", "e1"},
          {"fast", true},
          {"attach_ids", ["a1"]},
          {"before_item_id", "item_31"},
          {"extra_folders", []}
        ],
        do: assert({:error, :unknown_field} = Protocol.validate(Map.put(turn, field, value)))

    assert [change] = for(%{"type" => "coding_goal"} = change <- requests, do: change)
    assert :ok = Protocol.validate(%{change | "action" => "clear"})

    for bad <- ["resume", nil, ""],
        do: assert({:error, :invalid_field} = Protocol.validate(%{change | "action" => bad}))

    for field <- ~w(task_id expected_rev action),
        do: assert({:error, _} = Protocol.validate(Map.delete(change, field)))
  end

  test "every message can name the command it was written with, and a compress cannot" do
    path = Application.app_dir(:fermix_core, "priv/companion/fixtures/coding_requests.jsonl")
    requests = path |> File.stream!() |> Enum.map(&Jason.decode!/1)
    turns = for %{"type" => "coding_turn"} = turn <- requests, do: {turn["intent"], turn}
    assert [{"start", start}, {"build", _}, {"continue", _}, {"fork", _}, compact | _] = turns

    for {intent, turn} <- turns, intent in @messages do
      assert :ok = Protocol.validate(Map.put(turn, "command_id", "command_01"))
      refute Protocol.digest(Map.put(turn, "command_id", "command_01")) == Protocol.digest(turn)
    end

    for bad <- [nil, "", "two words", %{}, String.duplicate("a", 129)],
        do:
          assert({:error, :invalid_field} = Protocol.validate(Map.put(start, "command_id", bad)))

    assert {"compact", turn} = compact
    named = Map.put(turn, "command_id", "command_01")
    assert {:error, :unknown_field} = Protocol.validate(named)
  end

  # The home carries the switch both ways and adds none of its own, so a
  # linked computer whose engine never heard of it shows no switch and is
  # sent no word of it.
  test "the Ultracode switch crosses a link as it was said, and only when it was" do
    test = self()

    linked = fn view ->
      invoke = fn _, _, op, args, _, _ ->
        send(test, {:sent, op, args})
        {:ok, %Outcome{status: :ok, computer: "computer", result: %{"result" => view}}}
      end

      %{
        peer: %{device_id: "computer"},
        actor: "owner",
        stream: "connection",
        client: :phone,
        epoch: 1,
        home: "home",
        device: "phone",
        opts: [invoke: invoke]
      }
    end

    options = %{"type" => "coding_options", "agent" => "claude"}
    offered = %{"ultracode" => false, "version" => "1"}
    assert {:ok, ^offered} = Route.call(linked.(offered), options)
    earlier = %{"version" => "1"}
    assert {:ok, ^earlier} = Route.call(linked.(earlier), options)

    named = @start |> Map.put("ultracode", true)
    assert {:ok, _} = Route.call(linked.(%{}), named)
    assert_received {:sent, "start", %{"request" => ^named} = args}
    assert :ok = Coding.validate("start", args)
    assert {:ok, _} = Route.call(linked.(%{}), @start)
    assert_received {:sent, "start", %{"request" => unnamed}}
    refute Map.has_key?(unnamed, "ultracode")
  end

  test "a message names stored files by attach id, and steering names none" do
    named = Map.put(@start, "attach_ids", ["shot_01", "notes_02"])
    assert :ok = Protocol.validate(named)
    assert Protocol.digest(named) != Protocol.digest(@start)
    assert Protocol.digest(named) != Protocol.digest(%{named | "attach_ids" => ["shot_01"]})

    # Count and repeats are refused by the home with a sentence, not by closing.
    assert :ok = Protocol.validate(%{named | "attach_ids" => ~w(a a b c d e f g h)})

    for bad <- [[], "shot_01", ["../shot"], [String.duplicate("a", 65)], List.duplicate("a", 65)] do
      assert {:error, :invalid_field} = Protocol.validate(%{named | "attach_ids" => bad})
    end

    steer = %{
      "type" => "coding_steer",
      "coding_v" => 2,
      "request_id" => "r9",
      "executor_id" => "studio_02",
      "binding_revision" => 4,
      "action_window" => "w8",
      "expected_rev" => 2,
      "task_id" => "task_01",
      "turn_id" => "turn_01",
      "text" => "Also this."
    }

    assert :ok = Protocol.validate(steer)
    assert {:error, :unknown_field} = Protocol.validate(Map.put(steer, "attach_ids", ["shot_01"]))
  end

  test "a refused file is answered with its own sentence and no path" do
    sentence = "Codex cannot take the animation “spin.gif”. Attach a still picture instead."

    assert Protocol.error("r7", {:attachment_invalid, sentence}) == %{
             type: "coding_error",
             request_id: "r7",
             code: "attachment_invalid",
             message: sentence
           }

    assert %{code: "attachment_missing", message: missing} =
             Protocol.error("r8", :attachment_missing)

    assert missing == "Fermix no longer has a file this message names. Attach it again."

    assert %{code: "attachments_unsupported", message: unsupported} =
             Protocol.error("r9", :attachments_unsupported)

    assert unsupported =~ "files"
    assert %{code: "operation_failed"} = Protocol.error("r9", {:attachment_copy_failed, :enospc})
  end

  test "the session example names files on its own computer and answers a missing one" do
    dir = Application.app_dir(:fermix_core, "priv/companion")
    schema = dir |> Path.join("coding.schema.json") |> File.read!() |> Jason.decode!()

    frames =
      dir
      |> Path.join("fixtures/coding_session.jsonl")
      |> File.stream!()
      |> Enum.map(&Jason.decode!/1)

    [hello] = Enum.filter(frames, &(&1["type"] == "coding_hello"))
    assert [%{"attachments" => %{"max_files" => 8, "max_bytes" => max}}] = hello["targets"]
    assert is_integer(max) and max > 0

    turns = Enum.filter(frames, &(&1["type"] == "coding_turn"))
    assert Enum.map(turns, & &1["attach_ids"]) == [["shot_01", "notes_02"], ["log_03"]]

    for turn <- turns do
      assert :ok = Protocol.validate(turn)
      assert [] == FermixTestSupport.WireSchema.errors(turn, schema, schema)
    end

    assert [] !=
             FermixTestSupport.WireSchema.errors(
               Map.put(hd(turns), "attach_ids", Enum.map(1..9, &"f#{&1}")),
               schema,
               schema
             )

    [missing] = Enum.filter(frames, &(&1["code"] == "attachment_missing"))
    assert missing["request_id"] == List.last(turns)["request_id"]
    assert missing["message"] == Protocol.error(nil, :attachment_missing).message
  end

  test "bounded catalog filters and opaque history cursors round trip" do
    base = Map.take(@start, ~w(coding_v executor_id binding_revision request_id))

    list =
      Map.merge(base, %{
        "type" => "coding_list",
        "archived" => true,
        "search" => "One project",
        "filter" => "active",
        "automated" => false
      })

    assert :ok = Protocol.validate(list)

    wrong = [{"archived", 1}, {"filter", "deleted"}, {"search", <<0>>}, {"limit", 51}]

    for {key, value} <- [{"automated", "no"} | wrong] do
      assert {:error, :invalid_field} = Protocol.validate(Map.put(list, key, value))
    end

    history =
      Map.merge(base, %{
        "type" => "coding_history",
        "task_id" => "task",
        "cursor" => String.duplicate("a", 930)
      })

    assert :ok = Protocol.validate(history)
    assert :ok = Protocol.validate(Map.put(history, "subagent", "toolu_01FjfUsCvcWJdYC7VzPPMJJN"))
    assert {:error, :invalid_field} = Protocol.validate(Map.put(history, "subagent", "../a"))
    # An inbox is read from a place in its order or for what changed, not both.
    inbox = base |> Map.put("type", "coding_inbox") |> Map.merge(%{"after" => 3, "limit" => 5})
    assert :ok = Protocol.validate(inbox)
    assert :ok = Protocol.validate(inbox |> Map.delete("after") |> Map.put("before", "MS4x"))
    assert {:error, :invalid_field} = Protocol.validate(Map.put(inbox, "before", "MS4x"))

    assert {:error, :invalid_field} =
             Protocol.validate(Map.put(history, "cursor", String.duplicate("a", 1025)))

    asked = Map.delete(history, "cursor")

    for {type, key, good, bad} <- [
          {"coding_details", "before_seq", 1, 0},
          {"coding_details", "before_seq", 9, "9"},
          {"coding_open", "history", true, "yes"}
        ] do
      request = Map.put(asked, "type", type)
      assert :ok = Protocol.validate(Map.put(request, key, good))
      assert {:error, :invalid_field} = Protocol.validate(Map.put(request, key, bad))
    end

    details = Map.merge(asked, %{"type" => "coding_details", "after_seq" => 0})
    assert {:error, :unknown_field} = Protocol.validate(details)
  end

  test "a continuation carries an exact task, no provider or folder choice" do
    turn =
      @start
      |> Map.drop(~w(agent folder_id project_id))
      |> Map.merge(%{"intent" => "continue", "task_id" => "t77", "expected_rev" => 4})

    assert :ok = Protocol.validate(turn)
    assert {:error, _} = Protocol.validate(Map.put(turn, "agent", "claude"))
    assert {:error, _} = Protocol.validate(Map.delete(turn, "task_id"))
    assert {:error, _} = Protocol.validate(Map.put(turn, "expected_rev", 0))
  end
end

defmodule FermixCore.Coding.ProtocolUnnamedFaultTest do
  # An error reply for a fault that is no code, such as a listing's errno,
  # leaves its name only in the log, so this module has the log to itself.
  use ExUnit.Case, async: false
  alias FermixCore.Coding.Protocol

  test "a fault that is no code goes out as operation_failed and the log names it" do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{code: "operation_failed"} = Protocol.error("r", {:errno, 5})
        assert %{code: "operation_failed"} = Protocol.error("r", %{fault: "disk_io_5"})
      end)

    assert log =~ "{:errno, 5}" and log =~ "disk_io_5"
  end

  test "a linked computer's word that is no code goes out as operation_failed and the log names it" do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{code: "operation_failed"} = Protocol.error("r", {:linked, "Disk Full!"})
      end)

    assert log =~ ~s("Disk Full!")
  end
end
