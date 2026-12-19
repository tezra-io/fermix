defmodule FermixCoding.SessionTest do
  use ExUnit.Case, async: true

  alias FermixCoding.Driver
  alias FermixCoding.Session

  defp stopped do
    {:ok, initial, _} = Session.init({self(), "stream", %{}})

    Map.merge(initial, %{
      pgid: 999_999_999,
      port: nil,
      stopping: "subscriber_stalled",
      bytes: 2_100_000,
      signal: fn _, _ -> {:error, :eperm} end
    })
  end

  test "a denied final signal needs proof of disappearance before reporting the actual stop reason" do
    assert {:noreply, state} = Session.handle_info(:kill, stopped())
    refute_received {:out, _, _}
    assert {:stop, :normal, done} = Session.handle_info({:confirm_exit, state.check}, state)
    assert done.pgid == nil

    assert_receive {:out, "stream",
                    %{"type" => "exit", "error" => "subscriber_stalled", "bytes" => 2_100_000}}
  end

  test "a session ended by its supervisor kills the group before it closes the CLI's input" do
    test = self()
    port = Port.open({:spawn_executable, "/bin/cat"}, [:binary, :exit_status])
    {:os_pid, pgid} = Port.info(port, :os_pid)

    signal = fn group, sig ->
      send(test, {:signalled, sig, Port.info(port) != nil})
      FermixNif.kill_pgid(group, sig)
    end

    {:ok, initial, _} = Session.init({self(), "stream", %{}})
    state = %{initial | port: port, pgid: pgid, signal: signal}
    assert :ok = Session.terminate(:shutdown, state)
    assert_received {:signalled, :sigkill, true}
    refute Port.info(port)
  end

  test "a platform the worker has no launch for is refused by name" do
    assert {:error, :unsupported_platform} =
             FermixCoding.Wire.command("/bin/sh", ["-c", "true"], {:unix, :freebsd})

    assert {:ok, "/bin/sh", ["-c", "true"]} =
             FermixCoding.Wire.command("/bin/sh", ["-c", "true"], {:unix, :linux})
  end

  test "an unconfirmed group remains fenced and never produces a successful exit" do
    state = Map.put(stopped(), :probe, fn _ -> {:error, :eperm} end)
    assert {:noreply, state} = Session.handle_info(:kill, state)
    assert {:noreply, state} = Session.handle_info({:confirm_exit, state.check}, state)
    assert {:noreply, state} = Session.handle_info({:confirm_exit, state.check}, state)
    assert {:stop, _, _} = Session.handle_info({:confirm_exit, state.check}, state)
    assert_receive {:out, "stream", %{"type" => "exit", "error" => "cleanup_unconfirmed"}}
    refute_received {:out, _, _}
  end

  # A real session around a script that answers as Claude Code does.
  defp scripted(dir, script) do
    id = Driver.uuid()

    spec = %{
      "program" => "/bin/sh",
      "argv" => ["-c", "set -eu\n" <> String.replace(script, "SESSION", id)],
      "cwd" => dir,
      "env" => %{},
      "mode" => "interactive",
      "driver" => "claude",
      "vendor" => "claude",
      "session_id" => id
    }

    {:ok, pid} = GenServer.start_link(Session, {self(), "turn", spec})
    assert_receive {:out, "turn", %{"type" => "prepared"}}
    send(pid, {:control, %{"type" => "dispatch"}})
    {pid, id}
  end

  defp control(pid, message),
    do:
      send(pid, {:control, %{"type" => "input", "data" => Base.encode64(Jason.encode!(message))}})

  # The next event the session reports, acknowledging its chunk.
  defp event(pid) do
    assert_receive {:out, "turn", %{"type" => "data", "data" => data}}
    send(pid, {:control, %{"type" => "ack"}})
    data |> Base.decode64!() |> Jason.decode!()
  end

  @tag :tmp_dir
  test "a hold the driver bounded hands its expiry back and the turn ends completed",
       %{tmp_dir: dir} do
    script = ~S"""
    IFS= read -r init
    req=$(printf '%s' "$init" | sed -E 's/.*"request_id":"([^"]+)".*/\1/')
    printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{"current_permission_mode":"default","claude_code_version":"2.1.400"}}}\n' "$req"
    IFS= read -r prompt
    printf '{"type":"system","subtype":"init","session_id":"SESSION","cwd":"%s","permissionMode":"default","model":"m"}\n' "$PWD"
    printf '{"type":"result","subtype":"success","is_error":false,"session_id":"SESSION","queued_turn_count":1}\n'
    printf '{"type":"system","subtype":"api_retry"}\n'
    IFS= read -r never
    """

    {pid, id} = scripted(dir, script)
    control(pid, %{"type" => "open", "native_id" => nil})
    assert %{"type" => "bound", "native_id" => ^id} = event(pid)
    control(pid, %{"type" => "send", "text" => "Go"})
    assert %{"type" => "started"} = event(pid)
    # The frame after the held result says the session has taken it.
    assert %{"kind" => "progress"} = event(pid)
    send(pid, {:driver_after, %{"type" => "hold_expired", "held" => 1}})
    assert %{"type" => "result", "outcome" => "completed"} = event(pid)
    GenServer.stop(pid)
  end

  @tag :tmp_dir
  test "an answer to a request Claude withdrew is refused, and the turn runs on to its result",
       %{tmp_dir: dir} do
    script = ~S"""
    IFS= read -r init
    req=$(printf '%s' "$init" | sed -E 's/.*"request_id":"([^"]+)".*/\1/')
    printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{"current_permission_mode":"default","claude_code_version":"2.1.400"}}}\n' "$req"
    IFS= read -r prompt
    printf '{"type":"system","subtype":"init","session_id":"SESSION","cwd":"%s","permissionMode":"default","model":"m"}\n' "$PWD"
    printf '%s\n' '{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"b1","input":{"command":"make"}}}'
    printf '%s\n' '{"type":"control_cancel_request","request_id":"r1"}'
    IFS= read -r stop
    printf '{"type":"result","subtype":"success","is_error":false,"session_id":"SESSION"}\n'
    """

    {pid, id} = scripted(dir, script)
    control(pid, %{"type" => "open", "native_id" => nil})
    assert %{"type" => "bound", "native_id" => ^id} = event(pid)
    control(pid, %{"type" => "send", "text" => "Go"})
    assert %{"type" => "started"} = event(pid)
    assert %{"type" => "decision", "ref" => ref, "choices" => [allow | _]} = event(pid)
    assert %{"type" => "resolved", "ref" => ^ref} = event(pid)
    control(pid, %{"type" => "answer", "ref" => ref, "choice" => allow["id"], "answers" => %{}})

    assert %{"type" => "rejected", "control" => "answer", "reason" => "already_resolved"} =
             event(pid)

    control(pid, %{"type" => "interrupt"})
    assert %{"type" => "result", "outcome" => "completed"} = event(pid)
    assert_receive {:out, "turn", %{"type" => "exit", "exit" => 0}}
  end
end
