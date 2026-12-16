defmodule FermixCore.Coding.WorkerManagerTest do
  use ExUnit.Case, async: true

  alias FermixCore.BuildInfo
  alias FermixCore.Coding.WorkerBoot
  alias FermixCore.Coding.WorkerManager

  defp start_worker(opts \\ []) do
    start_supervised!(
      {WorkerManager, Keyword.merge([name: nil, record_group: fn _, _, _ -> :ok end], opts)}
    )
  end

  defp command(id, args \\ []) do
    %{
      id: id,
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

  test "a real second BEAM starts on demand, coalesces callers and exits after the last client" do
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
    assert %{status: :stopped, active: 0} = WorkerManager.status(target)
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
        driver: "codex",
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
        Task.async(fn ->
          {:ok, stream} = WorkerManager.start(command(id), target)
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

  test "the CLI never sees input unless its process group was recorded" do
    parent = self()

    record = fn _lease, gen, group ->
      send(parent, {:record, gen, group})
      {:error, :stale_generation}
    end

    target = start_worker(record_group: record)
    spec = Map.put(command("locked"), :lease, %{holder: "locked", generation: "old"})
    assert {:error, :stale_generation} = WorkerManager.start(spec, target)
    assert_receive {:record, gen, group}
    assert is_binary(gen) and group > 1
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
    assert %{status: :stopped} = WorkerManager.status(target)
  end
end
