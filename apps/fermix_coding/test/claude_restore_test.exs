defmodule FermixCoding.ClaudeRestoreTest do
  @moduledoc """
  A turn that only puts the files back as they were before one of the owner's messages
  (`restore_files`): what Claude Code is asked, what the turn waits for, and how it ends.
  """
  use ExUnit.Case, async: true

  alias FermixCoding.Claude
  alias FermixCoding.Driver

  @message "9b1c0c52-5a0e-4f53-9f0a-7d1f0a6f2c11"
  @began {:event, %{"type" => "started"}}

  test "Claude Code is asked for the files of one message, and the session stays loaded" do
    {s, id} = bound()
    assert {:ok, s, [@began, {:write, asked}]} = Claude.control(s, restore())
    request = %{"subtype" => "rewind_files", "user_message_id" => @message, "dry_run" => false}
    assert %{"type" => "control_request", "request" => ^request} = asked

    # What it says of the session meanwhile is no answer.
    assert {:ok, ^s, []} = Claude.native(s, %{"type" => "system", "subtype" => "status"})

    assert {:ok, idle, [{:event, done}]} = s |> answered(asked, back()) |> rested()
    assert done == %{"type" => "result", "outcome" => "completed", "idle" => true}

    # The next message is a turn of its own, in the same process.
    assert {:ok, next, [_accept, {:write, %{"type" => "user"}}]} =
             Claude.control(idle, %{"type" => "send", "text" => "Count the crates"})

    turn = next.turn
    assert {:ok, next, [{:event, began}]} = Claude.native(next, begins(id))
    assert %{"type" => "started", "native_turn" => ^turn} = began
    assert next.stage == :running
  end

  # A session at rest takes no message of another Claude Code session, and the files going
  # back is no reason for it to.
  test "a session at rest is asked the same, and says nothing of other sessions' messages" do
    idle = at_rest()
    assert {:ok, s, [@began, {:write, asked}]} = Claude.control(idle, restore())
    assert %{"request" => %{"subtype" => "rewind_files"}} = asked
    assert {:ok, %{stage: :idle}, [_done]} = s |> answered(asked, back()) |> rested()
  end

  test "files that did not go back fail the turn, in Claude Code's own words" do
    why = "No file checkpoint found for this message."

    for {answer, words} <- [
          {success(%{"canRewind" => false, "error" => why}), why},
          {%{"subtype" => "error", "error" => "File rewinding is not enabled"},
           "File rewinding is not enabled"},
          {success(%{"canRewind" => false}), nil},
          {success(nil), nil}
        ] do
      {s, _id} = bound()
      assert {:ok, s, [@began, {:write, asked}]} = Claude.control(s, restore())
      assert {:ok, %{stage: :done}, [{:event, error}]} = answered(s, asked, answer)
      assert %{"type" => "error", "code" => "files_not_restored"} = error
      assert error["vendor_message"] == words
    end
  end

  test "a file that is a link now did not go back, and the turn says so" do
    {s, _id} = bound()
    assert {:ok, s, [@began, {:write, asked}]} = Claude.control(s, restore())
    answer = success(%{"canRewind" => true, "skippedLinks" => 1})
    assert {:ok, %{stage: :done}, [{:event, error}]} = answered(s, asked, answer)
    assert error == %{"type" => "error", "code" => "files_partly_restored"}
  end

  # A reopened session can first answer what it had queued, and write files as it does.
  test "the files wait for a turn of Claude Code's own, and a stop meanwhile leaves them" do
    {s, id} = bound()
    assert {:ok, s, []} = Claude.native(s, begins(id))
    assert {:ok, waits, []} = Claude.control(s, restore())
    assert {:ok, asked, [@began, {:write, request}]} = Claude.native(waits, result(id))
    assert %{"request" => %{"user_message_id" => @message}} = request
    assert {:ok, %{stage: :idle}, [_done]} = asked |> answered(request, back()) |> rested()

    assert {:ok, stopped, [{:write, _}]} = Claude.control(waits, %{"type" => "interrupt"})
    assert {:ok, %{stage: :done}, told} = Claude.native(stopped, result(id))
    assert {:event, %{"type" => "result", "outcome" => "interrupted"}} = List.last(told)
  end

  # That turn is not the owner's, and nobody admitted it. It shows nothing, and ends with the
  # process, which the answer says by leaving no session at rest.
  test "a turn that Claude Code starts on its own meanwhile is not waited for" do
    {bound, id} = bound()
    said = %{"type" => "assistant", "session_id" => id, "message" => %{"content" => []}}

    for meanwhile <- [begins(id), said] do
      assert {:ok, s, [@began, {:write, asked}]} = Claude.control(bound, restore())
      assert {:ok, s, []} = Claude.native(s, meanwhile)
      assert {:ok, %{stage: :done}, [{:event, done}]} = answered(s, asked, back())
      assert done == %{"type" => "result", "outcome" => "completed"}
    end
  end

  # Files go back in one go, so there is no half of it to stop at.
  test "a stop that comes too late leaves the turn to end as the answer says" do
    for {answer, last} <- [
          {back(), %{"type" => "result", "outcome" => "completed"}},
          {success(%{"canRewind" => false}), %{"type" => "error", "code" => "files_not_restored"}}
        ] do
      {s, _id} = bound()
      assert {:ok, s, [@began, {:write, asked}]} = Claude.control(s, restore())
      assert {:ok, s, _interrupt} = Claude.control(s, %{"type" => "interrupt"})
      assert {:ok, %{stage: :done}, told} = answered(s, asked, answer)
      assert List.last(told) == {:event, last}
    end
  end

  test "it takes no steer and no second request, and needs a message to go back to" do
    {bound, _id} = bound()
    assert {:ok, s, [@began, {:write, _asked}]} = Claude.control(bound, restore())
    steer = %{"type" => "steer", "ref" => "steer-1", "text" => "And the shelf"}
    assert {:ok, ^s, [{:event, %{"type" => "rejected"}}]} = Claude.control(s, steer)
    assert {:error, :invalid_control} = Claude.control(s, restore())
    assert {:error, :invalid_control} = Claude.control(bound, %{"type" => "restore_files"})
  end

  defp restore, do: %{"type" => "restore_files", "message" => @message}
  defp back, do: success(%{"canRewind" => true, "skippedLinks" => 0})
  defp success(response), do: %{"subtype" => "success", "response" => response}

  defp answered(s, %{"request_id" => key}, answer) do
    response = Map.put(answer, "request_id", key)
    Claude.native(s, %{"type" => "control_response", "response" => response})
  end

  defp bound do
    id = Driver.uuid()
    spec = %{"session_id" => id, "permissions" => %{"mode" => "manual"}, "cwd" => "/orchard"}
    open = %{"type" => "open", "native_id" => id}
    assert {:ok, s, [{:write, init}]} = Claude.control(Claude.new(spec), open)

    said = %{
      "claude_code_version" => "2.1.358",
      "current_permission_mode" => "default",
      "sandbox_enabled" => false
    }

    assert {:ok, s, [_bound]} = answered(s, init, success(said))
    {s, id}
  end

  defp at_rest do
    {s, id} = bound()
    assert {:ok, s, _} = Claude.control(s, %{"type" => "send", "text" => "Count the crates"})
    assert {:ok, s, [_began]} = Claude.native(s, begins(id))
    assert {:ok, s, _done} = s |> Claude.native(result(id)) |> rested()
    s
  end

  defp begins(id),
    do: %{
      "type" => "system",
      "subtype" => "init",
      "cwd" => "/orchard",
      "session_id" => id,
      "permissionMode" => "default",
      "model" => "meadow"
    }

  defp result(id),
    do: %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => false,
      "session_id" => id,
      "uuid" => "result-1",
      "result" => "Twelve crates"
    }

  # The session rests once Claude Code has answered twice that it takes no message of another's.
  defp rested(told) do
    Enum.reduce(1..2, told, fn _, {:ok, %{stage: :closing} = s, actions} ->
      assert {:write, asked} = List.last(actions)
      answered(s, asked, success(nil))
    end)
  end
end
