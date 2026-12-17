defmodule FermixCore.Coding.ProtocolTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Route
  alias FermixCore.Computers.Capabilities.Coding
  alias FermixCore.Computers.Outcome

  @start %{
    "type" => "coding_turn",
    "coding_v" => 1,
    "intent" => "start",
    "executor_id" => "studio_02",
    "binding_revision" => 4,
    "request_id" => "request_15",
    "action_window" => "w8",
    "expected_rev" => 0,
    "agent" => "codex",
    "account_id" => "a7",
    "folder_id" => "checkout",
    "project_id" => "t21",
    "text" => "Run the tests."
  }

  test "pure discovery and evidence reads do not enter the linked change journal" do
    for read <- ~w(files preview blob details options decision review_options review_evidence
                    findings spec_files spec_read configuration destination projects brief_options
                    brief_list events notice inbox list history live folders children changes) do
      op = Coding.operation("coding_" <> read)
      assert op == "read", read
      refute Coding.recorded?(op, %{})
    end

    for write <- ~w(turn answer cancel dictation_chunk grant rebind project_create) do
      assert Coding.effect?(Coding.operation("coding_" <> write))
    end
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
      client: :phone,
      epoch: 1,
      home: "home",
      device: "phone",
      opts: [invoke: call]
    }

    Route.call(scope, %{"type" => op})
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
    refute Protocol.failure_message("unknown /private/home") =~ "private/home"
    assert Protocol.failure_message(nil) == nil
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
      result: %{text: String.duplicate("\n", 16_341)}
    }

    assert {:ok, line} = Protocol.encode_event(frame)
    assert byte_size(line) <= 32_768 and String.ends_with?(line, "\n")
    assert Jason.decode!(line)["coding_v"] == 1

    assert {:error, :frame_too_large} =
             Protocol.encode_event(put_in(frame.result.text, String.duplicate("\n", 16_384)))
  end

  test "a restricted session grants its own folder and opens the same task without browsing" do
    path = Application.app_dir(:fermix_core, "priv/companion/fixtures/coding_session.jsonl")
    frames = File.stream!(path) |> Enum.map(&Jason.decode!/1)
    [list, page, grant, reply, open] = Enum.take(frames, -5)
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

  test "a queued Stop has a stable receipt and a separate terminal result" do
    path = Application.app_dir(:fermix_core, "priv/companion/fixtures/coding_stop.jsonl")
    [stop, pending, query, outcome] = File.stream!(path) |> Enum.map(&Jason.decode!/1)
    assert :ok = Protocol.validate(stop)
    assert :ok = Protocol.validate(query)
    assert stop["request_id"] == query["original_request_id"]
    assert pending["result"]["status"] == "stop_pending"
    assert outcome["result"]["status"] == "interrupted"

    for key <- ~w(task_id turn_id executor_id) do
      assert stop[key] == pending["result"][key]
      assert stop[key] == outcome["result"][key]
    end
  end

  test "the notice exchange distinguishes a display from a read and advances the committed cursor" do
    path = Application.app_dir(:fermix_core, "priv/companion/fixtures/coding_notices.jsonl")

    [hello, event, fetch, view, display, presented, read, changed, mark] =
      File.stream!(path) |> Enum.map(&Jason.decode!/1)

    assert hello["notices_v"] == 1
    assert event["type"] == "coding_notice"

    for req <- [fetch, display, read] do
      assert :ok = Protocol.validate(req)
      assert event["notice_id"] == req["notice_id"]
      assert event["executor_id"] == req["executor_id"]
    end

    assert view["result"]["revision"] == display["expected_rev"]
    assert presented["result"]["presented"] == true
    assert changed["notice_cursor"] > view["result"]["cursor"]
    assert mark["result"]["read_revision"] == read["expected_rev"]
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

  test "local and linked errors agree and never include a raw path or a vendor diagnostic" do
    local = Protocol.error("req", {:workspace_locked, "/home/someone/private"})
    linked = Protocol.error("req", {:linked, "workspace_locked"})
    assert local == linked
    assert local.code == "workspace_locked" and local.message =~ "checkout"
    refute inspect(local) =~ "private"
    assert %{code: "operation_failed"} = Protocol.error("req", {:linked, "private output"})
    assert %{code: "stale_revision", revision: 3} = Protocol.error("req", {:stale_revision, 3})
  end

  test "one explicit Code scope, never inferred from a chat or list channel" do
    caps = %{"coding" => %{"version" => 1}}
    assert Protocol.offered?(caps, :mobile, 3)
    assert Protocol.offered?(caps, :companion, 8)
    refute Protocol.offered?(%{}, :companion, 8)
    refute Protocol.offered?(caps, :companion, 7)
    refute Protocol.offered?(caps, :mobile, 2)
    refute Protocol.offered?(%{"coding" => %{"version" => 2}}, :mobile, 3)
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
          ~w(coding_v executor_id binding_revision agent account_id folder_id request_id action_window expected_rev text intent) do
      assert {:error, _} = Protocol.validate(Map.delete(@start, field))
    end

    for {field, value} <- [
          {"type", "msg"},
          {"intent", "fork"},
          {"text", " "},
          {"coding_v", 2},
          {"agent", "unknown"},
          {"text", String.duplicate("x", 65_536)},
          {"expected_rev", -1},
          {"folder_id", "/tmp"}
        ] do
      assert {:error, _} = Protocol.validate(Map.put(@start, field, value))
    end
  end

  test "bounded catalog filters and opaque history cursors round trip" do
    base = Map.take(@start, ~w(coding_v executor_id binding_revision request_id))

    list =
      Map.merge(base, %{
        "type" => "coding_list",
        "archived" => true,
        "search" => "One project",
        "filter" => "active"
      })

    assert :ok = Protocol.validate(list)

    for {key, value} <- [{"archived", 1}, {"filter", "deleted"}, {"search", <<0>>}, {"limit", 51}] do
      assert {:error, :invalid_field} = Protocol.validate(Map.put(list, key, value))
    end

    history =
      Map.merge(base, %{
        "type" => "coding_history",
        "task_id" => "task",
        "cursor" => String.duplicate("a", 930)
      })

    assert :ok = Protocol.validate(history)

    assert {:error, :invalid_field} =
             Protocol.validate(Map.put(history, "cursor", String.duplicate("a", 1025)))
  end

  test "a continuation carries an exact task, no provider or folder choice" do
    turn =
      @start
      |> Map.drop(~w(agent account_id folder_id project_id))
      |> Map.merge(%{"intent" => "continue", "task_id" => "t77", "expected_rev" => 4})

    assert :ok = Protocol.validate(turn)
    assert {:error, _} = Protocol.validate(Map.put(turn, "agent", "claude"))
    assert {:error, _} = Protocol.validate(Map.delete(turn, "task_id"))
    assert {:error, _} = Protocol.validate(Map.put(turn, "expected_rev", 0))
  end
end
