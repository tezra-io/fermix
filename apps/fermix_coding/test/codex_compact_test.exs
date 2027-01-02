defmodule FermixCoding.CodexCompactTest do
  @moduledoc """
  A turn that only shortens its session (`compact`), as Codex's own request does it: what it is
  sent, when the turn begins, what it shows, and how it ends.
  """
  use ExUnit.Case, async: true

  alias FermixCoding.Codex

  @policy %{"sandbox" => "workspace-write", "reviewer" => "user", "approval" => "on-request"}
  @opened %{
    "thread" => %{"id" => "thread-A", "status" => %{"type" => "idle"}},
    "model" => "meadow",
    "cwd" => "/orchard",
    "approvalPolicy" => "on-request",
    "approvalsReviewer" => "user",
    "modelProvider" => "openai",
    "sandbox" => %{"type" => "workspaceWrite", "networkAccess" => false, "writableRoots" => []}
  }

  test "a thread is shortened at Codex's own request, which takes no words" do
    s = bound()
    for words <- ["Keep the shelf", "", nil], do: assert(refused?(s, %{"text" => words}))

    assert {:ok, s, [{:write, sent}]} = Codex.control(s, %{"type" => "compact"})
    assert %{"id" => 3, "method" => "thread/compact/start", "params" => params} = sent
    assert params == %{"threadId" => "thread-A"}
    assert refused?(s, %{})

    # On the thread that stays loaded behind it, it is the next request as a message is.
    {idle, _} = s |> begun("turn-1") |> compacted("turn-1") |> ended("turn-1")
    assert {:ok, again, [{:write, sent}]} = Codex.control(idle, %{"type" => "compact"})
    assert %{"id" => 4, "method" => "thread/compact/start"} = sent
    {idle, _} = again |> begun("turn-2") |> compacted("turn-2") |> ended("turn-2")

    send = %{"type" => "send", "text" => "Count the crates"}

    assert {:ok, next, [{:write, %{"id" => 5, "method" => "turn/start"}}]} =
             Codex.control(idle, send)

    # A message asks for no compaction, and its turn needs none to end well.
    assert {_idle, [{:event, %{"outcome" => "completed"}}]} =
             next |> begun("turn-3") |> ended("turn-3")
  end

  test "its turn is known from the start Codex says, whichever side of the answer it comes" do
    for order <- [:answer_first, :start_first] do
      s = asked()
      answer = %{"id" => 3, "result" => %{}}
      start = message("turn/started", "turn-1", %{"turn" => %{"id" => "turn-1"}})
      [first, second] = if order == :answer_first, do: [answer, start], else: [start, answer]
      assert {:ok, s, one} = Codex.native(s, first)
      assert {:ok, s, two} = Codex.native(s, second)
      assert [{:event, begun}] = one ++ two
      assert begun == %{"type" => "started", "native_turn" => "turn-1", "model" => "meadow"}
      assert %{stage: :running, turn: "turn-1"} = s
    end

    # Of a message's turn that answer is none Codex gives.
    assert {:ok, s, [_]} = Codex.control(bound(), %{"type" => "send", "text" => "Count"})
    assert {:error, :invalid_native_frame} = Codex.native(s, %{"id" => 3, "result" => %{}})

    # A request it refuses ends the turn.
    error = %{"id" => 3, "error" => %{"code" => -32_600, "message" => "No such thread"}}
    assert ends_it?(Codex.native(asked(), error))
  end

  test "it shows its one compaction, keeps what it used and ends well" do
    s = begun(asked(), "turn-1")

    for {method, phase} <- [{"item/started", "started"}, {"item/completed", "final"}] do
      assert {:ok, _, [{:event, item}]} = Codex.native(s, item(method, "turn-1"))
      assert %{"kind" => "compaction", "item_id" => "cmp-1", "phase" => ^phase} = item
    end

    totals = %{"inputTokens" => 900, "outputTokens" => 40, "totalTokens" => 940}
    used = message("thread/tokenUsage/updated", "turn-1", %{"tokenUsage" => %{"total" => totals}})
    assert {:ok, s, [{:event, %{"kind" => "usage", "input" => 900}}]} = Codex.native(s, used)

    assert {%{stage: :idle}, [{:event, done}]} = s |> compacted("turn-1") |> ended("turn-1")
    assert done == %{"type" => "result", "outcome" => "completed", "idle" => true}
  end

  test "a turn that did not shorten the thread failed, whatever it says" do
    s = begun(asked(), "turn-1")
    assert {:ok, started, [_item]} = Codex.native(s, item("item/started", "turn-1"))

    said = %{"id" => "msg-1", "type" => "agentMessage", "text" => "Nothing to shorten."}
    words = message("item/completed", "turn-1", %{"item" => said})
    assert {:ok, answered, [{:event, %{"kind" => "reply"}}]} = Codex.native(s, words)

    for s <- [s, started, answered] do
      assert {%{stage: :done}, [{:event, failed}]} = ended(s, "turn-1")
      assert %{"type" => "error", "code" => "not_compacted"} = failed
    end

    # One the owner stopped was stopped, and one Codex calls a failure is that failure.
    assert {%{stage: :done}, [{:event, %{"type" => "result", "outcome" => "interrupted"}}]} =
             ended(s, "turn-1", %{"status" => "interrupted"})

    full = %{"codexErrorInfo" => "contextWindowExceeded", "message" => "Too long"}

    assert {_s, [{:event, %{"type" => "error", "code" => "context_full"}}]} =
             ended(s, "turn-1", %{"status" => "failed", "error" => full})
  end

  defp refused?(s, more),
    do: Codex.control(s, Map.put(more, "type", "compact")) == {:error, :invalid_control}

  defp ends_it?({:ok, %{stage: :done}, [{:event, %{"type" => "error"}}]}), do: true
  defp ends_it?({:error, _why}), do: true
  defp ends_it?(_told), do: false

  defp bound do
    spec = %{
      "cwd" => "/orchard",
      "permissions" => @policy,
      "model" => "meadow",
      "extra_folders" => []
    }

    open = %{"type" => "open", "native_id" => nil}
    assert {:ok, s, [_initialize]} = Codex.control(Codex.new(spec), open)
    hello = %{"id" => 1, "result" => %{"userAgent" => "fermix/0.180.0"}}
    assert {:ok, s, [_initialized, _open]} = Codex.native(s, hello)
    assert {:ok, s, [_bound]} = Codex.native(s, %{"id" => 2, "result" => @opened})
    s
  end

  defp asked do
    assert {:ok, s, [_request]} = Codex.control(bound(), %{"type" => "compact"})
    s
  end

  defp begun(s, turn) do
    start = message("turn/started", turn, %{"turn" => %{"id" => turn}})
    assert {:ok, s, [{:event, %{"type" => "started"}}]} = Codex.native(s, start)
    s
  end

  defp compacted(s, turn) do
    assert {:ok, s, [_item]} = Codex.native(s, item("item/completed", turn))
    s
  end

  defp ended(s, turn, how \\ %{"status" => "completed"}) do
    done = message("turn/completed", turn, %{"turn" => Map.put(how, "id", turn)})
    assert {:ok, s, told} = Codex.native(s, done)
    {s, told}
  end

  defp item(method, turn),
    do: message(method, turn, %{"item" => %{"id" => "cmp-1", "type" => "contextCompaction"}})

  defp message(method, turn, params) do
    about = %{"threadId" => "thread-A", "turnId" => turn}
    %{"method" => method, "params" => Map.merge(about, params)}
  end
end
