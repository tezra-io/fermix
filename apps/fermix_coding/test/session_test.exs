defmodule FermixCoding.SessionTest do
  use ExUnit.Case, async: true

  alias FermixCoding.Driver
  alias FermixCoding.Session
  alias FermixCoding.Stream, as: NativeStream
  alias FermixCoding.Wire

  defp stopped do
    {:ok, initial, _} = Session.init({self(), "stream", %{}})

    Map.merge(initial, %{
      pgid: 999_999_999,
      port: nil,
      stopping: "subscriber_stalled",
      bytes: 2_100_000,
      kill: fn _ -> {:error, :eperm} end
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

  # A session over a real process group that is up, which reports each time it
  # asks or kills it and whether the CLI's input was still open then.
  defp grouped(script) do
    test = self()
    args = ["-c", script]
    port = Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, args: args])
    {:os_pid, pgid} = Port.info(port, :os_pid)
    on_exit(fn -> FermixNif.kill_pgid(pgid, :sigkill) end)
    assert_receive {^port, {:data, "ready\n"}}, 10_000

    {:ok, initial, _} = Session.init({self(), "stream", %{}})

    told = fn name, act ->
      fn group ->
        send(test, {:told, name, Port.info(port) != nil})
        act.(group)
      end
    end

    ends = %{ask: told.(:ask, initial.ask), kill: told.(:kill, initial.kill)}
    Map.merge(initial, Map.merge(ends, %{port: port, pgid: pgid}))
  end

  # A CLI that is asked to end can record what it ended, so one whose session
  # crashed or lost its supervisor is asked too.
  test "a session that ends on its own asks the CLI to end before it closes its input" do
    state = grouped("echo ready; read -r never")
    assert :ok = Session.terminate({:shutdown, :crashed}, state)
    assert_received {:told, :ask, true}
    refute_received {:told, _, _}
    assert FermixNif.check_pgid(state.pgid) == {:error, :esrch}
    refute Port.info(state.port)
  end

  test "a CLI that will not end when its session does is killed before its input closes" do
    state = grouped("trap '' TERM; echo ready; while :; do sleep 1; done")
    assert :ok = Session.terminate(:shutdown, state)
    assert_received {:told, :ask, true}
    assert_received {:told, :kill, true}
    refute Port.info(state.port)
  end

  test "a session already stopping its CLI kills it at once when it ends first" do
    state = %{grouped("echo ready; read -r never") | stopping: "cancelled"}
    assert :ok = Session.terminate(:shutdown, state)
    assert_received {:told, :kill, true}
    refute_received {:told, _, _}
  end

  defp input(line),
    do: {:control, %{"type" => "input", "data" => Base.encode64(line)}}

  # A turn that fails at once can have its CLI gone before the worker's next
  # write, the thread's name for one. The refusal it said is in the mailbox.
  test "a write the CLI has ended before never costs what it said" do
    %{port: port} = state = grouped("echo ready; read -r go; echo refused; exit 3")
    monitor = Port.monitor(port)
    Port.command(port, "go\n")
    assert_receive {:DOWN, ^monitor, :port, ^port, _}, 10_000

    state = %{state | kill: fn _ -> {:error, :esrch} end}
    assert {:noreply, state} = Session.handle_info(input("name\n"), state)
    assert_received {^port, {:data, _}} = said
    assert {:noreply, state} = Session.handle_info(said, state)
    assert_received {:out, "stream", %{"type" => "data", "data" => words}}
    assert Base.decode64!(words) == "refused\n"
    assert_received {^port, {:exit_status, 3}} = ended
    assert {:stop, :normal, _} = Session.handle_info(ended, state)
    assert_received {:out, "stream", %{"type" => "exit", "exit" => 3}}
  end

  # Two frames of one step in two writes: a CLI that ends once it has read the
  # first refuses the second, and the port goes with what it said unread.
  test "the frames of one step reach the CLI in one write" do
    %{port: port} = state = grouped("echo ready; exec cat >/dev/null")

    spec = %{
      "driver" => "Elixir.FermixCoding.Codex",
      "mode" => "interactive",
      "cwd" => "/",
      "extra_folders" => []
    }

    opening = Jason.encode!(%{"type" => "open", "native_id" => nil})
    {:ok, codec} = NativeStream.new(spec)
    {:ok, driver, [_initialize]} = NativeStream.control(codec, opening)
    agent = Jason.encode!(%{"id" => 1, "result" => %{"userAgent" => "fermix/0.177.4"}})

    1 = :erlang.trace(port, true, [:receive])
    state = %{state | driver: driver}
    assert {:noreply, _state} = Session.handle_info({port, {:data, agent <> "\n"}}, state)
    Port.command(port, "last")

    assert_receive {:trace, ^port, :receive, {_, {:command, frames}}}, 10_000
    assert_receive {:trace, ^port, :receive, {_, {:command, "last"}}}, 10_000
    refute_received {:trace, ^port, :receive, _}
    lines = frames |> IO.iodata_to_binary() |> String.split("\n", trim: true)
    methods = for line <- lines, do: Jason.decode!(line)["method"]
    assert methods == ["initialized", "thread/start"]
  end

  # The port goes with the refused write and no exit status follows, so
  # nothing else would ever end the turn.
  test "a CLI that closes its input and runs on is stopped, and what it said is handed over" do
    %{port: port} = state = grouped("exec 0<&-; echo ready; sleep 60")
    # The engine has yet to take what it was sent, so "words" waits its turn.
    state = %{state | outstanding: 32, bytes: 5, pending: :queue.from_list(["words"])}
    assert {:noreply, state} = Session.handle_info(input("go\n"), state)
    assert_receive {:EXIT, ^port, :epipe} = closed, 10_000
    assert {:noreply, state} = Session.handle_info(closed, state)
    assert state.stopping == "port_closed"
    assert_received {:told, :ask, false}
    refute_received {^port, {:exit_status, _}}

    assert {:noreply, state} = Session.handle_info({:control, %{"type" => "ack"}}, state)
    assert_received {:out, "stream", %{"type" => "data", "data" => words}}
    assert Base.decode64!(words) == "words"
    state = %{state | kill: fn _ -> {:error, :esrch} end}
    assert {:stop, :normal, _} = Session.handle_info(:kill, state)
    assert_received {:out, "stream", %{"type" => "exit", "error" => "port_closed"}}
  end

  # A Claude turn that ended before a steer was read, and a CLI that has just
  # said the agent has it.
  defp steered_open do
    id = Driver.uuid()
    frame = &Map.put(&1, "session_id", id)
    read = &frame.(%{"type" => "command_lifecycle", "command_uuid" => &1, "state" => "started"})
    begun = %{"type" => "system", "subtype" => "init", "cwd" => "/project", "model" => "m"}
    ended = %{"type" => "result", "subtype" => "success", "is_error" => false}

    said = fn s, frame ->
      {:ok, s, actions} = NativeStream.output(s, Jason.encode!(frame) <> "\n")
      {s, actions}
    end

    asked = fn s, control ->
      {:ok, s, [{:write, line} | _]} = NativeStream.control(s, Jason.encode!(control))
      {s, line}
    end

    spec = %{"driver" => "Elixir.FermixCoding.Claude", "mode" => "interactive"}
    {:ok, s} = NativeStream.new(Map.merge(spec, %{"session_id" => id, "cwd" => "/project"}))
    {s, opening} = asked.(s, %{"type" => "open", "native_id" => nil})
    info = %{"current_permission_mode" => "default", "claude_code_version" => "2.1.400"}
    answer = %{"subtype" => "success", "request_id" => opening["request_id"], "response" => info}
    {s, _bound} = said.(s, %{"type" => "control_response", "response" => answer})
    {s, prompt} = asked.(s, %{"type" => "send", "text" => "Go"})
    {s, _started} = said.(s, frame.(Map.put(begun, "permissionMode", "default")))
    {s, []} = said.(s, read.(prompt["uuid"]))
    {s, steer} = asked.(s, %{"type" => "steer", "ref" => "s1", "text" => "Also the log"})
    {s, [{:after, _, _}]} = said.(s, frame.(ended))
    {s, []} = said.(s, read.(steer["uuid"]))
    {s, steer["uuid"]}
  end

  # The engine still takes one word of a turn it has decided on: that the agent
  # had read a steer.
  test "a session the engine cancels first says which steers the agent has" do
    {driver, uuid} = steered_open()
    state = %{grouped("echo ready; read -r never") | driver: driver}
    assert {:noreply, state} = Session.handle_info({:control, %{"type" => "cancel"}}, state)
    assert state.stopping == "cancelled"
    assert_received {:out, "stream", %{"type" => "data", "data" => opened}}
    assert_received {:out, "stream", %{"type" => "data", "data" => taken}}
    refute_received {:out, "stream", _}

    assert %{"type" => "started", "native_turn" => ^uuid} =
             opened |> Base.decode64!() |> Jason.decode!()

    assert %{"type" => "accepted", "ref" => "s1"} = taken |> Base.decode64!() |> Jason.decode!()
  end

  test "the setup reads are two of the worker's launch modes" do
    assert FermixCoding.Wire.modes() == ~w(interactive one_shot probe account)
    assert FermixCoding.Wire.setup_modes() == ~w(probe account)
    assert FermixCoding.Wire.setup_modes() -- FermixCoding.Wire.modes() == []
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

  # A real interactive session around a plain script, with no vendor driver,
  # and the private file it keeps the CLI's stderr in.
  defp plain(dir, script) do
    spec = %{
      "program" => "/bin/sh",
      "argv" => ["-c", script],
      "cwd" => dir,
      "env" => %{},
      "mode" => "interactive"
    }

    {:ok, pid} = GenServer.start_link(Session, {self(), "plain", spec})
    assert_receive {:out, "plain", %{"type" => "prepared"}}
    {pid, :sys.get_state(pid).stderr}
  end

  @tag :tmp_dir
  test "a CLI that fails at once leaves its last words in the exit and nothing on disk",
       %{tmp_dir: dir} do
    {pid, path} = plain(dir, "printf 'error: unknown option --permission-mode\\n' >&2; exit 2")
    assert File.regular?(path)
    ref = Process.monitor(pid)
    send(pid, {:control, %{"type" => "dispatch"}})
    words = "error: unknown option --permission-mode\n"
    assert_receive {:out, "plain", %{"type" => "exit", "exit" => 2, "stderr" => ^words}}
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    refute File.exists?(path)
  end

  @tag :tmp_dir
  test "the kept stderr stays bounded however much the CLI writes there", %{tmp_dir: dir} do
    script = ~S"""
    head -c 2000000 /dev/zero | tr '\000' x >&2
    printf 'last words\n' >&2
    echo ready
    IFS= read -r never
    """

    {pid, path} = plain(dir, script)
    send(pid, {:control, %{"type" => "dispatch"}})
    assert_receive {:out, "plain", %{"type" => "data", "data" => data}}, 10_000
    assert Base.decode64!(data) == "ready\n"
    send(pid, :trim_stderr)
    _ = :sys.get_state(pid)
    kept = File.read!(path)
    assert byte_size(kept) <= 4_096
    assert String.ends_with?(kept, "xlast words\n")
    GenServer.stop(pid)
    refute File.exists?(path)
  end

  # A name that is no driver's is refused before its program starts.
  @tag :tmp_dir
  test "a launch whose driver is no driver ends before its program starts", %{tmp_dir: dir} do
    spec = once(dir, "echo ran > ran", []) |> Map.put("driver", "Elixir.FermixCoding.Wire")
    {:ok, pid} = GenServer.start_link(Session, {self(), "turn", spec})
    ref = Process.monitor(pid)
    assert_receive {:out, "turn", %{"type" => "exit", "error" => "invalid_launch"}}
    assert_receive {:DOWN, ^ref, :process, ^pid, _over}
    refute File.exists?(Path.join(dir, "ran"))
  end

  # Its message is its last argument, exactly as it was written, and it finds an empty
  # input where a program that stays up is spoken with.
  @tag :tmp_dir
  test "a program that runs once has its message as it is, an empty input and its errors apart",
       %{tmp_dir: dir} do
    script = ~S"""
    printf '%s' "$1" > message
    cat > input
    echo '{"type":"sheet","id":"noise","by":"nobody"}' >&2
    echo '{"type":"sheet","id":"s-1","by":"paper-9"}'
    exit 4
    """

    message = "--help \"quoted\" $(touch taken) `touch taken`; é\n-x 'last'"
    {:ok, pid} = GenServer.start_link(Session, {self(), "turn", once(dir, script, [message])})
    assert_receive {:out, "turn", %{"type" => "prepared"}}
    send(pid, {:control, %{"type" => "dispatch"}})
    assert %{"type" => "bound", "native_id" => "s-1"} = event(pid)
    assert_receive {:out, "turn", %{"type" => "exit", "exit" => 4, "stderr" => said}}, 10_000
    assert said =~ "noise"
    assert File.read!(Path.join(dir, "message")) == message
    assert File.read!(Path.join(dir, "input")) == ""
    refute File.exists?(Path.join(dir, "taken"))
  end

  defp once(dir, script, args) do
    %{
      "program" => "/bin/sh",
      "argv" => ["-c", script, "paper" | args],
      "cwd" => dir,
      "env" => %{"PATH" => "/usr/bin:/bin"},
      "mode" => "interactive",
      "driver" => "Elixir.FermixTestSupport.PaperDriver",
      "vendor" => "paper",
      "launch" => %{"runs" => "once", "message" => "argument", "no_result" => "unknown"}
    }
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
      "driver" => "Elixir.FermixCoding.Claude",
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

  # A new session whose turn has its result, and a CLI that has yet to answer
  # what it is told as the turn closes; `rest` is what it does then.
  defp closing(dir, rest) do
    script =
      ~S"""
      IFS= read -r init
      req=$(printf '%s' "$init" | sed -E 's/.*"request_id":"([^"]+)".*/\1/')
      printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{"current_permission_mode":"default","claude_code_version":"2.1.400"}}}\n' "$req"
      IFS= read -r prompt
      printf '{"type":"system","subtype":"init","session_id":"SESSION","cwd":"%s","permissionMode":"default","model":"m"}\n' "$PWD"
      """ <> rest

    {pid, id} = scripted(dir, script)
    control(pid, %{"type" => "open", "native_id" => nil})
    assert %{"type" => "bound", "native_id" => ^id} = event(pid)
    control(pid, %{"type" => "send", "text" => "Go"})
    assert %{"type" => "started"} = event(pid)
    pid
  end

  @result ~S(printf '{"type":"result","subtype":"success","is_error":false,"session_id":"SESSION"}\n')

  @tag :tmp_dir
  test "a CLI that never answers as its turn closes leaves it to a stop, which ends it completed",
       %{tmp_dir: dir} do
    # The frame after the refusal it read says the turn is closing.
    waits =
      ~S(IFS= read -r refusal; printf '{"type":"system","subtype":"api_retry"}\n'; read -r never)

    pid = closing(dir, @result <> "\n" <> waits)
    assert %{"kind" => "progress"} = event(pid)
    control(pid, %{"type" => "interrupt"})
    assert %{"type" => "result", "outcome" => "completed"} = ended = event(pid)
    refute Map.has_key?(ended, "idle")
    GenServer.stop(pid)
  end

  @tag :tmp_dir
  test "a CLI that ends as its turn closes, by its exit or its closed input, ended it completed",
       %{tmp_dir: dir} do
    for {rest, left} <- [
          {@result <> "; IFS= read -r refusal; exit 3", %{"exit" => 3}},
          {"exec 0<&-; " <> @result <> "; sleep 60", %{"error" => "port_closed"}}
        ] do
      pid = closing(dir, rest)
      assert %{"type" => "result", "outcome" => "completed"} = ended = event(pid)
      refute Map.has_key?(ended, "idle")
      assert_receive {:out, "turn", %{"type" => "exit"} = exit}, 10_000
      assert Map.take(exit, Map.keys(left)) == left
    end
  end

  @tag :tmp_dir
  test "a frame the driver refuses ends the turn naming the check, apart from the vendor's words",
       %{tmp_dir: dir} do
    script = ~S"""
    IFS= read -r init
    printf '{"type":"system","subtype":"init","session_id":"SESSION","cwd":"/elsewhere","permissionMode":"default","model":"m"}\n'
    IFS= read -r never
    """

    {pid, _id} = scripted(dir, script)
    control(pid, %{"type" => "open", "native_id" => nil})
    refusal = event(pid)

    assert refusal == %{
             "type" => "error",
             "code" => "binding_mismatch",
             "detail" => "init for another folder in stage opening"
           }

    assert FermixCoding.Wire.failure_detail(refusal) == refusal["detail"]
    assert FermixCoding.Wire.failure_words(refusal) == nil
    GenServer.stop(pid)
  end

  test "a refusal's detail travels as one bounded line, and only on an event that ends a turn" do
    event =
      FermixCoding.Wire.failure(
        :incompatible,
        nil,
        "init in\nstage " <> String.duplicate("o", 400)
      )

    assert event["detail"] =~ ~r/\Ainit in stage o+\z/
    assert byte_size(event["detail"]) <= 200
    refute Map.has_key?(event, "vendor_message")
    refute Map.has_key?(FermixCoding.Wire.failure(:incompatible), "detail")
    assert FermixCoding.Wire.failure_detail(%{"type" => "result", "detail" => "x"}) == nil
  end

  # The engine hides the keys in it, so it is sent more of it than an app is.
  @tag :tmp_dir
  test "a line that is no JSON object ends the turn with the end of that line, for the engine to cut",
       %{tmp_dir: dir} do
    script = ~S"""
    IFS= read -r init
    printf 'Start \303'; head -c 5000 /dev/zero | tr '\000' a; printf ' \377 end\n'
    IFS= read -r never
    """

    {pid, _id} = scripted(dir, script)
    control(pid, %{"type" => "open", "native_id" => nil})
    said = event(pid)
    assert %{"type" => "error", "code" => "invalid_event", "line" => line} = said
    assert line == String.duplicate("a", 4_090) <> " \uFFFD end"
    assert Wire.failure_line(said) == line
    assert Wire.failure_words(said) == nil
    GenServer.stop(pid)
  end

  test "of a program's last words the engine keeps the end, its keys hidden before the cut" do
    hide = &String.replace(&1, ~r/key-[a-z]{8,}/, "[hidden]")
    assert Wire.last_words("One.\n\n  Two\u200B:\tthree\r\n", hide) == "One. Two: three"
    # A key that a cut would leave the end of, and one whose parts a dropped character joins.
    key = "key-" <> String.duplicate("a", 40)
    assert Wire.last_words(key <> " " <> String.duplicate("b", 480), hide) =~ ~r/\A\S*\] b+\z/
    assert Wire.last_words("key-aaaa\u200Baaaa", hide) == "[hidden]"

    for {words, kept} <- [
          {String.duplicate("a", 501), String.duplicate("a", 500)},
          {"a" <> String.duplicate("🪁", 125), String.duplicate("🪁", 125)},
          {String.duplicate("🪁", 126) <> "z", String.duplicate("🪁", 124) <> "z"},
          {"first " <> String.duplicate("b", 499), String.duplicate("b", 499)}
        ],
        do: assert(Wire.last_words(words, hide) == kept)

    for none <- [nil, "", " \n\t\u200B", <<255>>, 7],
        do: assert(Wire.last_words(none, hide) == nil)
  end

  test "the line of an event is read only where it can be one, and only of an end" do
    ended = %{"type" => "error", "code" => "invalid_event"}
    assert Wire.failure_line(Map.put(ended, "line", "Update me")) == "Update me"
    assert Wire.failure_line(ended) == nil
    assert Wire.failure_line(Map.put(ended, "line", %{})) == nil
    assert Wire.failure_line(Map.put(ended, "line", String.duplicate("a", 12_289))) == nil
    assert Wire.failure_line(%{"type" => "item", "line" => "Update me"}) == nil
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
