defmodule FermixCoding.CodexRewindTest do
  @moduledoc """
  A message that goes in where an earlier one stood, as Codex does it: the thread is taken back
  first, or copied up to there, and what is sent where Codex refuses.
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
  @send %{"type" => "send", "text" => "Count the crates", "rewind_to" => "turn-7"}

  test "the message goes in once Codex took back the turn it stands in the place of" do
    assert {:ok, s, [{:write, asked}]} = Codex.control(bound(), @send)
    assert %{"method" => "thread/revert", "params" => params, "id" => id} = asked
    assert params == %{"threadId" => "thread-A", "beforeTurnId" => "turn-7"}

    # What Codex tells each client of it is no answer.
    told = %{"method" => "thread/reverted", "params" => %{"threadId" => "thread-A"}}
    assert {:ok, s, []} = Codex.native(s, told)

    assert {:ok, s, [{:write, sent}]} = Codex.native(s, %{"id" => id, "result" => %{}})
    assert %{"method" => "turn/start", "id" => 3, "params" => turn} = sent
    assert [%{"type" => "text", "text" => "Count the crates"}] = turn["input"]
    assert {%{stage: :idle}, [_result]} = s |> begun("turn-8") |> ended("turn-8")
  end

  test "a thread that stays loaded is taken back where it is, each time anew" do
    {idle, _} = bound() |> plain() |> begun("turn-1") |> ended("turn-1")

    for {at, turn} <- [{4, "turn-1"}, {4, "turn-2"}] do
      send = %{@send | "rewind_to" => turn}
      assert {:ok, s, [{:write, %{"id" => ^at} = asked}]} = Codex.control(idle, send)
      assert %{"method" => "thread/revert", "params" => %{"beforeTurnId" => ^turn}} = asked

      assert {:ok, s, [{:write, %{"method" => "turn/start", "id" => next}}]} =
               Codex.native(s, %{"id" => at, "result" => %{}})

      assert next == at + 1
      {again, _} = s |> begun("turn-9") |> ended("turn-9")
      assert {:ok, _s, [{:write, %{"method" => "turn/start"}}]} = Codex.control(again, plain())
    end
  end

  test "a place Codex does not go back to ends the turn with nothing sent" do
    assert {:ok, s, [{:write, %{"id" => id}}]} = Codex.control(bound(), @send)
    error = %{"code" => -32_600, "message" => "thread/revert only supports paginated threads"}

    assert {:ok, %{stage: :done}, [{:event, failed}]} =
             Codex.native(s, %{"id" => id, "error" => error})

    assert %{"type" => "error", "code" => "not_rewound", "vendor_message" => words} = failed
    assert words == "thread/revert only supports paginated threads"
  end

  test "a stop that comes before the thread is back is refused, as one before a turn began" do
    assert {:ok, s, [_revert]} = Codex.control(bound(), @send)
    assert {:ok, ^s, [{:event, refused}]} = Codex.control(s, %{"type" => "interrupt"})
    assert %{"type" => "rejected", "control" => "interrupt"} = refused
    assert {:error, :invalid_control} = Codex.control(s, @send)
  end

  test "a copy ends before the turn, and the message goes in as any does" do
    fork = %{"type" => "open", "native_id" => nil, "fork_of" => "thread-A"}
    assert %{"beforeTurnId" => "turn-7"} = opening(Map.put(fork, "rewind_to", "turn-7"))
    refute is_map_key(opening(fork), "beforeTurnId")
  end

  test "a place that is no turn's name is refused" do
    for place <- ["", 7, %{}, nil] do
      send = %{@send | "rewind_to" => place}
      assert Codex.control(bound(), send) == {:error, :invalid_control}
    end
  end

  defp opening(open) do
    assert {:ok, s, [_initialize]} = Codex.control(new(), open)
    assert {:ok, _s, [_initialized, {:write, asked}]} = Codex.native(s, hello())
    assert %{"method" => "thread/fork", "params" => %{"threadId" => "thread-A"} = params} = asked
    params
  end

  defp new do
    spec = %{"cwd" => "/orchard", "permissions" => @policy, "model" => "meadow"}
    Codex.new(Map.put(spec, "extra_folders", []))
  end

  defp hello, do: %{"id" => 1, "result" => %{"userAgent" => "fermix/0.180.0"}}

  defp bound do
    assert {:ok, s, [_]} = Codex.control(new(), %{"type" => "open", "native_id" => nil})
    assert {:ok, s, [_initialized, _open]} = Codex.native(s, hello())
    assert {:ok, s, [_bound]} = Codex.native(s, %{"id" => 2, "result" => @opened})
    s
  end

  defp plain, do: Map.delete(@send, "rewind_to")

  defp plain(s) do
    assert {:ok, s, [{:write, %{"method" => "turn/start"}}]} = Codex.control(s, plain())
    s
  end

  defp begun(s, turn) do
    start = message("turn/started", turn, %{"turn" => %{"id" => turn}})
    assert {:ok, s, [{:event, %{"type" => "started"}}]} = Codex.native(s, start)
    s
  end

  defp ended(s, turn) do
    done = message("turn/completed", turn, %{"turn" => %{"id" => turn, "status" => "completed"}})
    assert {:ok, s, told} = Codex.native(s, done)
    {s, told}
  end

  defp message(method, turn, params) do
    about = %{"threadId" => "thread-A", "turnId" => turn}
    %{"method" => method, "params" => Map.merge(about, params)}
  end
end
