defmodule FermixCore.Coding.WorkerManagerTest do
  use ExUnit.Case, async: true

  alias FermixCoding.Wire
  alias FermixCore.BuildInfo
  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Executor.WorkerBoot
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.CodingStore

  defp start_worker(opts \\ []) do
    start_supervised!({WorkerManager, Keyword.merge([name: nil], opts)})
  end

  defp command(id, args \\ []) do
    store = CodingStore.start!()

    claim = %{
      actor: "owner",
      source: :code,
      roots: [],
      home: "test",
      generation: id,
      holder: id,
      request_id: id,
      action: "start",
      expected_rev: 0,
      digest: id,
      limit: 1
    }

    assert {:ok, {:new, ^id}} = MachineStore.operation({:reserve, claim}, server: store)

    %{
      id: id,
      lease: %{holder: id, generation: id, store: store},
      vendor: "codex",
      mode: "interactive",
      source: "code",
      program: "/bin/cat",
      argv: args,
      cwd: System.tmp_dir!(),
      env: %{"LANG" => "C"},
      task_id: "task_" <> id,
      turn_id: "turn_" <> id
    }
  end

  test "a matching build cannot report the personal application tree or claim the engine PID" do
    identity = BuildInfo.identity()
    apps = ~w(kernel stdlib compiler elixir logger crypto jason fermix_nif fermix_coding)

    good = %{
      "type" => "hello",
      "version" => identity.product_version,
      "build" => identity.build_id,
      "source" => identity.source_commit,
      "pid" => System.pid() <> "1",
      "applications" => apps
    }

    assert :ok = WorkerBoot.verify(good, identity.build_id)

    for fields <- [
          %{"pid" => System.pid()},
          %{"pid" => "bad"},
          %{"applications" => ["fermix_core" | apps]},
          %{"applications" => List.delete(apps, "fermix_coding")},
          %{"applications" => []}
        ] do
      assert {:error, :worker_mismatch} =
               WorkerBoot.verify(Map.merge(good, fields), identity.build_id)
    end
  end

  test "a failed spawn is a confirmed operation failure and does not lose the other session" do
    worker = start_worker()
    assert {:ok, other} = WorkerManager.start(command("open"), worker)
    assert {:error, :launch_failed} = WorkerManager.start(command("bad-argument", [512]), worker)
    assert %{active: 1, status: :ready} = WorkerManager.status(worker)
    assert :ok = WorkerManager.cancel(other)
    ref = other.ref
    assert_receive {:command_host_exit, ^ref, {:error, :cancelled}}, 10_000
  end

  test "a run of any harness on the list starts, and one of an unknown name does not" do
    worker = start_worker()
    named = fn id, vendor -> %{command(id) | vendor: vendor} end
    assert {:ok, %{ref: ref} = run} = WorkerManager.start(named.("sheet", "paper"), worker)
    assert {:error, :invalid_launch} = WorkerManager.start(named.("pane", "cursor"), worker)
    assert :ok = WorkerManager.cancel(run)
    assert_receive {:command_host_exit, ^ref, {:error, :cancelled}}, 10_000
  end

  test "worker exits distinguish a verified child cleanup from an unconfirmed session crash" do
    for reason <-
          ~w(input_stalled port_closed invalid_input launch_failed invalid_launch start_failed)a do
      assert {:error, ^reason} = Wire.exit_result(%{"error" => Atom.to_string(reason)})
    end

    for code <- ~w(session_lost cleanup_unconfirmed unrecognized) do
      assert WorkerManager.unconfirmed?(Wire.exit_result(%{"error" => code}))
    end

    assert {:ok, %{truncated?: true}} = Wire.exit_result(%{"error" => "output_limit"})
  end

  test "a CLI's exit carries the last words it wrote to stderr, or why they could not be read" do
    assert {:ok, %{exit: 2, truncated?: false, stderr: "bad flag\n"}} =
             Wire.exit_result(%{"exit" => 2, "stderr" => "bad flag\n"})

    assert {:ok, %{exit: 2, stderr_error: "eacces"}} =
             Wire.exit_result(%{"exit" => 2, "stderr_error" => "eacces"})

    assert {:ok, %{exit: 0, truncated?: false} = plain} = Wire.exit_result(%{"exit" => 0})
    refute Map.has_key?(plain, :stderr)
  end

  test "a blocked writer bounds pending input but preserves credit, cancellation and other operations" do
    worker = start_worker()
    assert {:ok, %{ref: ref} = a} = WorkerManager.start(command("first"), worker)
    assert {:ok, %{ref: other} = b} = WorkerManager.start(command("other"), worker)
    assert :ok = WorkerManager.input(b, "before\n")
    assert_receive {:command_host_data, ^other, "before\n"}, 10_000
    assert %{writer: writer} = :sys.get_state(worker)
    :ok = :sys.suspend(writer)

    try do
      data = :binary.copy("x", 600_000)
      assert :ok = WorkerManager.input(a, data)
      assert :ok = WorkerManager.input(a, data)
      assert {:error, :backpressure} = WorkerManager.input(a, data)
      assert :ok = WorkerManager.ack(b)
      assert :ok = WorkerManager.cancel(a)
      assert %{active: 2, status: :ready} = WorkerManager.status(worker)
    after
      :ok = :sys.resume(writer)
    end

    assert_receive {:command_host_exit, ^ref, {:error, reason}}, 15_000
    assert reason in [:cancelled, :input_stalled]
    assert :ok = WorkerManager.input(b, "after\n")
    assert_receive {:command_host_data, ^other, "after\n"}, 10_000
    assert :ok = WorkerManager.cancel(b)
  end

  test "a real second BEAM starts on demand and coalesces callers" do
    target = start_worker()
    assert %{status: :stopped} = WorkerManager.status(target)
    assert {:ok, a} = WorkerManager.start(command("a"), target)
    assert {:ok, b} = WorkerManager.start(command("b"), target)

    assert %{pid: pid, generation: generation, status: :ready, active: 2, applications: apps} =
             WorkerManager.status(target)

    assert pid != System.pid()
    assert "fermix_coding" in apps
    refute Enum.any?(apps, &(&1 in ~w(fermix_core fermix_channels fermix_web phoenix exqlite)))
    assert a.generation == generation and b.generation == generation
    assert :ok = WorkerManager.input(a, "test\n")
    ref = a.ref
    assert_receive {:command_host_data, ^ref, "test\n"}, 10_000
    WorkerManager.ack(a)
    assert :ok = WorkerManager.cancel(a)
    assert_receive {:command_host_exit, ^ref, {:error, :cancelled}}, 10_000
    assert %{pid: ^pid, active: 1} = WorkerManager.status(target)
    assert {:error, :stale_operation} = WorkerManager.input(a, "again")
    assert :ok = WorkerManager.cancel(b)
    ref_b = b.ref
    assert_receive {:command_host_exit, ^ref_b, {:error, :cancelled}}, 10_000
    assert %{pid: ^pid, active: 0} = WorkerManager.status(target)
  end

  test "an idle worker takes the next operation, and ends once nothing used it for its wait" do
    target = start_worker()
    assert {:ok, first} = WorkerManager.start(command("first"), target)
    %{pid: pid} = WorkerManager.status(target)
    ended(first)
    assert %{status: :ready, active: 0, pid: ^pid} = WorkerManager.status(target)
    first_wait = idle_wait(target)

    assert {:ok, second} = WorkerManager.start(command("second"), target)
    assert second.generation == first.generation
    assert %{active: 1, pid: ^pid} = WorkerManager.status(target)
    assert %{idle: nil} = :sys.get_state(target)

    # A wait that ended as the next operation came is no reason to stop.
    send(target, {:idle, first_wait})
    assert %{status: :ready, active: 1, pid: ^pid} = WorkerManager.status(target)

    ended(second)
    send(target, {:idle, first_wait})
    assert %{status: :ready, pid: ^pid} = WorkerManager.status(target)

    send(target, {:idle, idle_wait(target)})
    assert %{status: :stopped, active: 0, pid: nil} = WorkerManager.status(target)
    assert gone?(String.to_integer(pid))

    assert {:ok, third} = WorkerManager.start(command("third"), target)
    assert third.generation != first.generation
    ended(third)
  end

  test "a worker still starting as its only caller goes is kept for the next one" do
    target = start_worker()
    test = self()
    spec = command("left")

    leave = fn ->
      WorkerManager.request(spec, target)
      send(test, :requested)
    end

    # The caller is gone before the manager takes its launch, so the manager
    # hears of it as it starts the VM and well before that VM can answer. That
    # word can still come behind a call made here, so it is waited for.
    :ok = :sys.suspend(target)
    {caller, watch} = spawn_monitor(leave)
    assert_receive :requested, 10_000
    assert_receive {:DOWN, ^watch, :process, ^caller, :normal}, 10_000
    :ok = :sys.install(target, {tells(test, caller), :waits})
    :ok = :sys.resume(target)
    assert_receive {:gone, ^caller}, 10_000
    assert %{operations: left, port: port, idle: {_, _}} = :sys.get_state(target)
    assert left == %{} and is_port(port)
    assert {:ok, next} = WorkerManager.start(command("next"), target)
    assert %{port: ^port, idle: nil} = :sys.get_state(target)
    ended(next)
  end

  test "stopping the manager ends its idle worker" do
    target = start_worker()
    assert {:ok, only} = WorkerManager.start(command("only"), target)
    ended(only)
    assert %{active: 0, pid: pid} = WorkerManager.status(target)
    assert :ok = stop_supervised(WorkerManager)
    assert gone?(String.to_integer(pid))
  end

  test "an idle worker that is lost waits for nothing and the next operation starts a new one" do
    target = start_worker()
    assert {:ok, first} = WorkerManager.start(command("first"), target)
    ended(first)
    wait = idle_wait(target)
    %{port: port} = :sys.get_state(target)
    send(target, {port, {:data, "invalid envelope"}})
    assert %{status: :stopped, active: 0} = WorkerManager.status(target)
    assert %{idle: nil} = :sys.get_state(target)

    assert {:ok, next} = WorkerManager.start(command("next"), target)
    assert next.generation != first.generation
    send(target, {:idle, wait})
    assert %{status: :ready, active: 1} = WorkerManager.status(target)
    ended(next)
  end

  # Says once that the manager takes the word of `caller`'s end. The manager is
  # `:sensitive`, so nothing it receives can be traced.
  defp tells(test, caller) do
    fn
      :waits, {:in, {:DOWN, _ref, :process, ^caller, _reason}}, _state ->
        send(test, {:gone, caller})
        :done

      :waits, _event, _state ->
        :waits
    end
  end

  defp ended(%{ref: ref} = stream) do
    assert :ok = WorkerManager.cancel(stream)
    assert_receive {:command_host_exit, ^ref, {:error, :cancelled}}, 10_000
  end

  defp idle_wait(target) do
    assert %{idle: {timer, token}} = :sys.get_state(target)
    assert Process.read_timer(timer) in 60_001..300_000
    token
  end

  test "the real execution VM speaks Codex RPC and only sends projected events back" do
    server = start_worker()

    script = ~S"""
    set -eu
    IFS= read -r init
    printf 'vendor-stderr-fixture\n' >&2
    case "$init" in *initialize*) ;; *) exit 31 ;; esac
    printf '%s\n' '{"id":1,"result":{"userAgent":"fermix/0.177.4"}}'
    IFS= read -r initialized
    IFS= read -r start
    case "$start" in *thread/start*) ;; *) exit 32 ;; esac
    printf '{"id":2,"result":{"thread":{"id":"a"},"cwd":"%s","approvalPolicy":"on-request","approvalsReviewer":"user","sandbox":{"type":"readOnly"},"model":"gpt","modelProvider":"openai"}}\n' "$PWD"
    IFS= read -r turn
    printf '%s\n' '{"id":3,"result":{"turn":{"id":"t"}}}' '{"method":"item/reasoning/textDelta","params":{"threadId":"a","turnId":"t","delta":"secret"}}' '{"method":"turn/completed","params":{"threadId":"a","turn":{"id":"t","status":"completed"}}}'
    """

    spec =
      Map.merge(command("interactive"), %{
        cwd: "/",
        driver: "Elixir.FermixCoding.Codex",
        extra_folders: [],
        program: "/bin/sh",
        argv: ["-c", script]
      })

    assert {:ok, stream} = WorkerManager.start(spec, server)

    assert :ok =
             WorkerManager.input(stream, Jason.encode!(%{type: "open", native_id: nil}) <> "\n")

    assert %{"type" => "bound", "native_id" => "a"} = next_message(stream)

    assert :ok =
             WorkerManager.input(stream, Jason.encode!(%{type: "send", text: "example"}) <> "\n")

    assert %{"type" => "started"} = next_message(stream)
    assert %{"type" => "result", "outcome" => "completed"} = next_message(stream)
    ref = stream.ref
    assert_receive {:command_host_exit, ^ref, {:ok, %{exit: 0}}}, 10_000
  end

  defp next_message(%{ref: ref} = stream) do
    assert_receive {:command_host_data, ^ref, data}, 10_000
    WorkerManager.ack(stream)
    Jason.decode!(data)
  end

  test "a paid turn is never given a wall clock, idle timeout or a caller-selected mode" do
    target = start_worker()

    assert {:error, :interactive_timeout} =
             WorkerManager.start(Map.put(command("i"), :timeout_ms, 1), target)

    assert {:error, :invalid_execution_scope} =
             WorkerManager.start(%{command("j") | source: "job"}, target)

    assert %{status: :stopped} = WorkerManager.status(target)
  end

  test "concurrent subscribers have independent credit and cannot cancel each other" do
    target = start_worker()
    test_pid = self()

    clients =
      for id <- ["a", "b"] do
        spec = command(id)

        Task.async(fn ->
          {:ok, stream} = WorkerManager.start(spec, target)
          send(test_pid, {:attached, self(), stream})

          receive do
            :finish -> WorkerManager.cancel(stream)
          after
            30_000 -> flunk("test did not release clients")
          end
        end)
      end

    streams =
      for t <- clients do
        pid = t.pid
        assert_receive {:attached, ^pid, stream}, 15_000
        assert {:error, :stale_operation} = WorkerManager.cancel(stream)
        stream
      end

    assert Enum.uniq_by(streams, & &1.generation) |> length() == 1

    for t <- clients do
      send(t.pid, :finish)
      assert :ok = Task.await(t, 15_000)
    end
  end

  test "an injected acknowledgement cannot dispatch interactive work without a real claim" do
    target = start_worker(record_group: fn _, _, _ -> :ok end)

    assert {:error, :missing_reservation} =
             WorkerManager.start(Map.delete(command("unsafe"), :lease), target)
  end

  test "the CLI never sees input unless its process group was recorded" do
    target = start_worker()
    spec = command("locked")
    stale = put_in(spec.lease.generation, "old")
    assert {:error, :stale_generation} = WorkerManager.start(stale, target)

    assert {:ok, %{count: 1}} =
             MachineStore.operation(:restart_snapshot, server: spec.lease.store)

    refute_received {:command_host_data, _, _}
  end

  test "an unconfirmed cleanup fences the operation even if the worker is still connected" do
    assert WorkerManager.unconfirmed?({:error, {:cleanup_unconfirmed, :denied}})
    assert WorkerManager.unconfirmed?({:error, :worker_lost})
    refute WorkerManager.unconfirmed?({:error, :cancelled})
    refute WorkerManager.unconfirmed?({:ok, %{exit: 0}})
  end

  test "a non-reading owner loses only its own stream and normal commands still finish" do
    server = start_worker()
    assert {:ok, other} = WorkerManager.start(command("quiet"), server)
    noisy = %{command("noisy") | program: "/usr/bin/head", argv: ["-c", "3145728", "/dev/zero"]}
    assert {:ok, %{ref: ref}} = WorkerManager.start(noisy, server)
    assert_receive {:command_host_exit, ^ref, {:error, {:subscriber_stalled, bytes}}}, 15_000
    assert bytes > 0
    assert :ok = WorkerManager.input(other, "healthy\n")
    stable = other.ref
    assert_receive {:command_host_data, ^stable, "healthy\n"}, 10_000
    assert :ok = WorkerManager.cancel(other)
    assert_receive {:command_host_exit, ^stable, {:error, :cancelled}}, 10_000
  end

  test "a one-shot deadline stays scoped to that command" do
    server = start_worker()

    spec =
      Map.merge(command("timeout"), %{
        program: "/bin/sleep",
        argv: ["30"],
        mode: "one_shot",
        source: "chat",
        timeout_ms: 150
      })

    assert {:ok, %{ref: ref}} = WorkerManager.start(spec, server)
    assert_receive {:command_host_exit, ^ref, {:error, {:timeout, 150}}}, 10_000
  end

  test "no model prompt or process starts through a mismatched worker" do
    target = start_worker(expected_build: "bogus")
    assert {:error, :worker_mismatch} = WorkerManager.start(command("mismatch"), target)
    assert %{status: :stopped, active: 0} = WorkerManager.status(target)
    assert Process.alive?(target)
  end

  test "a worker lost after acceptance reports an uncertain outcome exactly once" do
    target = start_worker(restart_budget: 1)
    assert {:ok, %{ref: ref}} = WorkerManager.start(command("interrupted"), target)
    %{port: port} = :sys.get_state(target)
    send(target, {port, {:data, "invalid envelope"}})
    assert_receive {:command_host_exit, ^ref, {:error, :worker_lost}}, 10_000
    assert %{status: :suspended} = WorkerManager.status(target)
    assert {:error, :worker_unavailable} = WorkerManager.start(command("second"), target)
    refute_received {:command_host_exit, ^ref, _}

    assert %{budget_timer: {_, token}} = :sys.get_state(target)
    send(target, {:renew_budget, make_ref()})
    assert %{status: :suspended} = WorkerManager.status(target)
    send(target, {:renew_budget, token})
    assert %{status: :stopped, active: 0} = WorkerManager.status(target)
    assert {:ok, fresh} = WorkerManager.start(command("fresh-request"), target)
    assert :ok = WorkerManager.cancel(fresh)
  end

  test "a lost worker asks each operation's store to check its fences again" do
    target = start_worker(restart_budget: 2)
    spec = command("lost-writer")
    store = spec.lease.store
    session = :trace.session_create(:worker_lost_recheck, self(), [])
    on_exit(fn -> :trace.session_destroy(session) end)
    1 = :trace.process(session, store, true, [:receive])
    assert {:ok, %{ref: ref}} = WorkerManager.start(spec, target)
    %{port: port} = :sys.get_state(target)
    send(target, {port, {:data, "invalid envelope"}})
    assert_receive {:command_host_exit, ^ref, {:error, :worker_lost}}, 10_000
    assert_receive {:trace, ^store, :receive, {:"$gen_cast", :recheck_fences}}
  end

  test "a lost worker leaves an exit it already reported to its reap acknowledgement" do
    target = start_worker(restart_budget: 1)
    spec = %{command("reported") | program: "/bin/sh", argv: ["-c", "read line"]}
    store = spec.lease.store
    session = :trace.session_create(:worker_lost_reported, self(), [])
    on_exit(fn -> :trace.session_destroy(session) end)
    assert {:ok, %{ref: ref} = stream} = WorkerManager.start(spec, target)
    1 = :trace.process(session, store, true, [:receive])
    :ok = :sys.suspend(store)
    assert :ok = WorkerManager.input(stream, "done\n")
    assert_receive {:trace, ^store, :receive, {:"$gen_cast", {:reaped, ^target, ^ref, _}}}, 10_000

    %{port: port} = :sys.get_state(target)
    send(target, {port, {:data, "invalid envelope"}})
    assert %{status: :suspended} = WorkerManager.status(target)
    refute_received {:command_host_exit, ^ref, _}

    :ok = :sys.resume(store)
    assert_receive {:command_host_exit, ^ref, {:ok, %{exit: 0}}}, 10_000
    assert %{status: :suspended, active: 0} = WorkerManager.status(target)
  end

  # Freezes the worker VM: it keeps its pipes and answers nothing.
  defp freeze_worker(target) do
    %{port: port} = :sys.get_state(target)
    {:os_pid, pid} = Port.info(port, :os_pid)

    on_exit(fn ->
      System.cmd("kill", ["-KILL", Integer.to_string(pid)], stderr_to_stdout: true)
    end)

    assert {_, 0} = System.cmd("kill", ["-STOP", Integer.to_string(pid)])
    pid
  end

  defp gone?(pid, tries \\ 500)
  defp gone?(_pid, 0), do: false

  defp gone?(pid, tries) do
    case FermixNif.check_pgid(pid) do
      {:error, :esrch} ->
        true

      _present ->
        # sleep: the OS sends no event when a process group is reaped
        Process.sleep(20)
        gone?(pid, tries - 1)
    end
  end

  test "a worker that stops answering a launch is lost at its bound and its VM killed" do
    target = start_worker(restart_budget: 2)
    assert {:ok, %{ref: running}} = WorkerManager.start(command("running"), target)
    pid = freeze_worker(target)

    launch = WorkerManager.request(command("stalled"), target)
    %{operations: %{"stalled" => %{deadline: {_, token}}}} = :sys.get_state(target)
    send(target, {:deadline, "stalled", token})

    assert_receive {:command_host_exit, ^running, {:error, :transport_timeout}}, 10_000
    reply = :gen_server.receive_response(launch.request, 10_000)
    assert {:reply, {:error, :transport_timeout}} = reply

    assert %{exiting: exiting} = :sys.get_state(target)
    assert {exit_token, ^pid} = Enum.find(exiting, &(elem(&1, 1) == pid))
    send(target, {:group_exit, exit_token})
    assert gone?(pid)
  end

  test "a cancel the worker never confirms is lost at its bound" do
    target = start_worker(restart_budget: 2)
    assert {:ok, %{ref: ref} = stream} = WorkerManager.start(command("silent-stop"), target)
    freeze_worker(target)
    assert :ok = WorkerManager.cancel(stream)
    %{operations: %{"silent-stop" => %{deadline: {_, token}}}} = :sys.get_state(target)
    send(target, {:deadline, "silent-stop", token})
    assert_receive {:command_host_exit, ^ref, {:error, :transport_timeout}}, 10_000
  end

  # A coding CLI runs each command in a process group of its own and ends it
  # only when it is asked to end itself. It prints that group once the command
  # has it and the CLI is ready to be asked. With `deaf` it ignores the asking.
  @cli ~S"""
  $| = 1;
  pipe(my $read, my $write);
  my $command = fork;
  if (!$command) { setpgrp(0, 0); syswrite($write, "x"); sleep 600; exit }
  sysread($read, my $ready, 1);
  $SIG{TERM} = $ARGV[0] eq "deaf" ? "IGNORE" : sub { kill TERM => $command; exit 0 };
  print "$command\n";
  sleep 600;
  """

  defp commanding(target, id, how \\ "listening") do
    spec = %{command(id) | program: "/usr/bin/perl", argv: ["-e", @cli, how]}
    assert {:ok, %{ref: ref, pgid: cli} = stream} = WorkerManager.start(spec, target)
    assert_receive {:command_host_data, ^ref, line}, 10_000
    command = line |> String.trim() |> String.to_integer()
    on_exit(fn -> for group <- [cli, command], do: FermixNif.kill_pgid(group, :sigkill) end)
    assert FermixNif.check_pgid(command) == :ok
    %{ref: stream.ref, stream: stream, cli: cli, command: command}
  end

  # A command left at work would write in a checkout that reads as free once
  # the CLI's own group is gone.
  # Claude asks `ps` which processes its command has before it ends them, so on
  # a busy computer it is as good as deaf within the time it is given.
  test "an engine killed outright takes the running command of every CLI with it" do
    child = Supervisor.child_spec({WorkerManager, name: nil}, restart: :temporary)
    target = start_supervised!(child)
    running = for how <- ["listening", "deaf"], do: commanding(target, how, how)
    Process.exit(target, :kill)
    for %{cli: cli, command: command} <- running, do: assert(gone?(cli) and gone?(command))
  end

  test "a cancelled CLI that will not end when asked is killed, its command with it" do
    target = start_worker()
    %{ref: ref, stream: stream, cli: cli, command: command} = commanding(target, "deaf", "deaf")
    assert :ok = WorkerManager.cancel(stream)
    assert_receive {:command_host_exit, ^ref, {:error, :cancelled}}, 10_000
    assert gone?(cli) and gone?(command)
  end

  test "a lost worker's CLIs are asked to end, so their commands end too" do
    target = start_worker(restart_budget: 2)
    %{ref: ref, cli: cli, command: command} = commanding(target, "asked")
    freeze_worker(target)
    %{port: port} = :sys.get_state(target)
    send(target, {port, {:data, "invalid envelope"}})
    assert_receive {:command_host_exit, ^ref, {:error, :worker_lost}}, 10_000
    assert gone?(cli) and gone?(command)
  end

  test "a lost worker's CLI that will not end when asked is killed, its command with it" do
    target = start_worker(restart_budget: 2)
    %{ref: ref, cli: cli, command: command} = commanding(target, "deaf", "deaf")
    freeze_worker(target)
    %{port: port} = :sys.get_state(target)
    send(target, {port, {:data, "invalid envelope"}})
    assert_receive {:command_host_exit, ^ref, {:error, :worker_lost}}, 10_000
    assert gone?(cli) and gone?(command)
  end

  for how <- ["listening", "deaf"] do
    test "a stopped manager leaves neither a #{how} CLI, its command nor its worker behind" do
      target = start_worker()
      %{cli: cli, command: command} = commanding(target, "stopped", unquote(how))
      worker = freeze_worker(target)
      :ok = stop_supervised(WorkerManager)
      assert gone?(cli) and gone?(worker) and gone?(command)
    end
  end

  # Takes one call and holds it until the test says to answer, so the caller's
  # own 5 s bound is what ends the wait.
  defp unanswering_host(test) do
    receive do
      {:"$gen_call", from, message} ->
        send(test, {:holding, message})

        receive do
          {:answer_late, sync} ->
            GenServer.reply(from, :ok)
            send(test, {:answered, sync})
        end
    end
  end

  test "a call the worker host never answers returns transport_timeout at its bound" do
    test = self()
    host = spawn_link(fn -> unanswering_host(test) end)
    stream = %{host: host, ref: make_ref(), generation: "g", pgid: 4242}

    assert {:error, :transport_timeout} = WorkerManager.input(stream, "late")
    assert_received {:holding, {:input, _, "late"}}

    sync = make_ref()
    send(host, {:answer_late, sync})
    assert_receive {:answered, ^sync}
    refute_received {_, :ok}

    gone = spawn(fn -> :ok end)
    ref = Process.monitor(gone)
    assert_receive {:DOWN, ^ref, :process, ^gone, _}
    assert {:error, :worker_unavailable} = WorkerManager.cancel(%{stream | host: gone})
  end

  test "a one-shot command's exit is awaited one cancel bound past its own limit" do
    target = start_worker()

    spec =
      Map.merge(command("bounded"), %{
        program: "/bin/sleep",
        argv: ["30"],
        mode: "one_shot",
        source: "chat",
        timeout_ms: 60_000
      })

    assert {:ok, %{ref: ref} = stream} = WorkerManager.start(spec, target)
    %{operations: %{"bounded" => %{deadline: {timer, _}}}} = :sys.get_state(target)
    assert Process.read_timer(timer) in 60_001..70_000
    assert :ok = WorkerManager.cancel(stream)
    assert_receive {:command_host_exit, ^ref, {:error, :cancelled}}, 10_000
  end

  # Answers one probe as the manager does, and confirms its cancel with the
  # exit before the reply, so that exit is already queued when cancel returns.
  defp silent_manager do
    receive do
      {:"$gen_call", from, {:launch, %{mode: "probe"}, nil}} ->
        stream = %{host: self(), ref: make_ref(), generation: "g", pgid: 4242}
        GenServer.reply(from, {:prepared, stream, 4242})
        silent_manager(from, stream.ref)
    end
  end

  defp silent_manager({owner, _}, ref) do
    receive do
      {:"$gen_call", from, {:dispatch, ^ref}} ->
        GenServer.reply(from, :ok)
        silent_manager({owner, nil}, ref)

      {:"$gen_call", from, {:cancel, ^ref}} ->
        send(owner, {:command_host_exit, ref, {:error, :cancelled}})
        GenServer.reply(from, :ok)
    end
  end

  test "a probe the worker never answers takes its own exit with it when it gives up" do
    manager = spawn_link(&silent_manager/0)

    spec = %{
      id: "silent-probe",
      vendor: "codex",
      mode: "probe",
      source: "setup",
      program: "/bin/cat",
      argv: [],
      cwd: System.tmp_dir!(),
      env: %{},
      max_output_bytes: 1024,
      timeout_ms: 1
    }

    assert {:error, :transport_timeout} = Native.run(spec, worker: manager)
    refute_received {:command_host_exit, _, _}
  end

  test "a command finishes with its own output and inherited secrets absent" do
    target = start_worker()
    spec = %{command("probe") | program: "/usr/bin/env", mode: "probe", source: "setup"}
    assert {:ok, %{ref: ref}} = WorkerManager.start(spec, target)
    assert_receive {:command_host_data, ^ref, chunk}, 10_000
    assert chunk =~ "LANG=C"
    refute chunk =~ "FERMIX_HOME"
    refute chunk =~ "CODEX_HOME"
    assert_receive {:command_host_exit, ^ref, {:ok, %{exit: 0}}}, 10_000
    assert %{active: 0} = WorkerManager.status(target)
  end
end
