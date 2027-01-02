defmodule FermixCore.Coding.CodexReaderTest do
  @moduledoc """
  One app-server for every read of a Codex home, asked one read at a time. The
  stand-in notes each start in `starts` and each read it gets in `reads`,
  answers a read with its thread and the start that answered it, and does what
  a thread named after a fault asks for. A read of `held` is answered once the
  test lets it go. It pads a large answer with `printf`: `tr`, which takes a
  byte at a time, needed 17 s for three of them on GitHub's Intel Macs.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixCore.Coding.Executor.CodexReader
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixTestSupport.CodexReaders
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.WatchedProcess

  # A stand-in CLI starts through the worker's VM, which a busy runner is slow to boot.
  @arrival_ms 30_000

  @script ~S"""
  #!/bin/sh
  set -eu
  echo started >> "$HOME/starts"
  start=$(wc -l < "$HOME/starts" | tr -d ' ')
  while IFS= read -r line; do
    id=${line#*'"id":'}; id=${id%%[!0-9]*}
    thread=${line#*'"threadId":"'}; thread=${thread%%'"'*}
    case "$line" in *'"threadId"'*) echo "$thread" >> "$HOME/reads" ;; esac
    case "$line" in
      *'"initialized"'*) ;;
      *'"initialize"'*)
        while [ -e "$HOME/hold" ]; do sleep 0.02; done
        echo '{"id":1,"result":{"userAgent":"codex-cli/0.179.0"}}' ;;
      *'"threadId":"held"'*)
        echo '{"method":"thread/started","params":{}}'
        until [ -e "$HOME/let-go" ]; do sleep 0.02; done
        printf '{"id":%s,"result":{"thread":"held","start":%s}}\n' "$id" "$start" ;;
      *'"threadId":"large-'*)
        printf '{"id":%s,"result":{"thread":"%s","text":"%6000000s"}}\n' "$id" "$thread" '' ;;
      *'"threadId":"refused"'*) printf '{"id":%s,"error":{"code":-32600,"message":"no"}}\n' "$id" ;;
      *'"threadId":"asks"'*) printf '{"id":%s,"method":"item/tool/call","params":{}}\n' "$id" ;;
      *'"threadId":"garbled"'*) echo 'not a message' ;;
      *'"threadId":"long"'*) printf '%17000000s' '' ;;
      *'"threadId":"ends"'*) exit 3 ;;
      *) printf '{"id":%s,"result":{"thread":"%s","start":%s}}\n' "$id" "$thread" "$start" ;;
    esac
  done
  """

  setup do
    home = SafeRm.make_tmp_dir!("codex-reader")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    exe = Path.join(home, "codex")
    install(exe, @script)
    worker = start_supervised!({WorkerManager, name: nil})

    opts =
      [
        worker: worker,
        home: home,
        user: "owner",
        path: "/bin:/usr/bin",
        codex_home: Path.join(home, "codex-state"),
        system_root: home
      ] ++ CodexReaders.start!()

    %{home: home, exe: exe, opts: opts, worker: worker}
  end

  test "reads one after another share an app-server", ctx do
    assert {:ok, %{"thread" => "a", "start" => 1}} = read(ctx, "a")
    assert {:ok, %{"thread" => "b", "start" => 1}} = read(ctx, "b")
    assert {:ok, %{"start" => 1}} = CodexReader.call(ctx.exe, "thread/list", %{}, ctx.opts)
    assert starts(ctx) == 1
  end

  test "reads that meet an app-server still starting are all answered by it", ctx do
    File.write!(Path.join(ctx.home, "hold"), "")
    reads = for n <- 1..5, do: Task.async(fn -> read(ctx, "t#{n}") end)
    reader = eventually(fn -> one_reader(ctx) end)
    eventually(fn -> :queue.len(:sys.get_state(reader).waiting) == 5 end)
    SafeRm.rm!(Path.join(ctx.home, "hold"))

    for {result, n} <- reads |> Task.await_many(@arrival_ms) |> Enum.with_index(1) do
      name = "t#{n}"
      assert {:ok, %{"thread" => ^name, "start" => 1}} = result
    end
  end

  # Codex would answer both at once, and what the worker holds for a reader
  # that takes its time is bounded.
  test "Codex has one read at a time, and each gets its own answer", ctx do
    held = Task.async(fn -> read(ctx, "held") end)
    eventually(fn -> asked?(ctx) end)
    later = for n <- 1..3, do: Task.async(fn -> read(ctx, "t#{n}") end)
    eventually(fn -> :queue.len(:sys.get_state(one_reader(ctx)).waiting) == 3 end)
    assert reads(ctx) == ["held"]
    let_go(ctx)
    assert {:ok, %{"thread" => "held"}} = Task.await(held, @arrival_ms)

    for {result, n} <- later |> Task.await_many(@arrival_ms) |> Enum.with_index(1) do
      name = "t#{n}"
      assert {:ok, %{"thread" => ^name, "start" => 1}} = result
    end

    assert length(reads(ctx)) == 4
  end

  test "answers of several megabytes, asked for together, all arrive whole", ctx do
    asked = for n <- 1..3, do: Task.async(fn -> read(ctx, "large-#{n}") end)

    for {result, n} <- asked |> Task.await_many(@arrival_ms) |> Enum.with_index(1) do
      name = "large-#{n}"
      assert {:ok, %{"thread" => ^name, "text" => text}} = result
      assert byte_size(text) == 6_000_000
    end

    assert starts(ctx) == 1
  end

  test "a reader ends once nobody has read for its wait, and its app-server with it", ctx do
    assert {:ok, %{"start" => 1}} = read(ctx, "a")
    reader = one_reader(ctx)
    ref = Process.monitor(reader)
    {timer, token} = :sys.get_state(reader).idle
    assert Process.read_timer(timer) in 60_001..300_000

    # The wait starts again with each read.
    assert {:ok, %{"start" => 1}} = read(ctx, "b")
    send(reader, {:idle, token})
    {_timer, token} = :sys.get_state(reader).idle
    assert WorkerManager.status(ctx.worker).active == 1

    send(reader, {:idle, token})
    assert_receive {:DOWN, ^ref, :process, ^reader, :normal}, @arrival_ms
    assert WorkerManager.status(ctx.worker).active == 0
    assert {:ok, %{"start" => 2}} = read(ctx, "c")
  end

  test "an engine that stops finds no app-server left to end", ctx do
    assert {:ok, _} = read(ctx, "a")
    assert WorkerManager.status(ctx.worker).active == 1
    :ok = DynamicSupervisor.terminate_child(ctx.opts[:readers], one_reader(ctx))
    assert WorkerManager.status(ctx.worker).active == 0
  end

  # As the execution runtime stops its readers when their registry fell over.
  test "a reader whose registry is gone still ends its app-server", ctx do
    assert {:ok, _} = read(ctx, "a")
    reader = one_reader(ctx)
    ref = WatchedProcess.monitor!(reader)
    :ok = stop_supervised(ctx.opts[:active])
    :ok = DynamicSupervisor.terminate_child(ctx.opts[:readers], reader)
    assert_receive {:DOWN, ^ref, :process, ^reader, :shutdown}, @arrival_ms
    assert WorkerManager.status(ctx.worker).active == 0
  end

  test "a wait that ran before a read does not end the reader under it", ctx do
    assert {:ok, _} = read(ctx, "a")
    reader = one_reader(ctx)
    {_timer, token} = :sys.get_state(reader).idle
    held = Task.async(fn -> read(ctx, "held") end)
    eventually(fn -> asked?(ctx) end)
    send(reader, {:idle, token})
    assert :sys.get_state(reader).idle == nil
    let_go(ctx)
    assert {:ok, %{"thread" => "held", "start" => 1}} = Task.await(held, @arrival_ms)
    assert {_timer, _token} = :sys.get_state(reader).idle
    assert starts(ctx) == 1
  end

  # It keeps no heap for the five minutes it may wait after a large answer.
  test "a reader with nothing to read sleeps", ctx do
    assert {:ok, _} = read(ctx, "large-1")
    reader = one_reader(ctx)

    eventually(fn ->
      {:current_function, {_module, name, _arity}} = Process.info(reader, :current_function)
      name in [:hibernate, :loop_hibernate]
    end)
  end

  test "a read that reaches a reader on its way out is asked of the next one", ctx do
    assert {:ok, %{"start" => 1}} = read(ctx, "a")
    reader = one_reader(ctx)
    {_timer, token} = :sys.get_state(reader).idle
    :ok = :sys.suspend(reader)
    send(reader, {:idle, token})
    late = Task.async(fn -> read(ctx, "late") end)
    eventually(fn -> {:message_queue_len, 2} == Process.info(reader, :message_queue_len) end)
    :ok = :sys.resume(reader)
    assert {:ok, %{"thread" => "late", "start" => 2}} = Task.await(late, @arrival_ms)
  end

  test "a read Codex refuses leaves its reader as it was", ctx do
    assert {:error, :rpc_rejected} = read(ctx, "refused")
    assert {:ok, %{"start" => 1}} = read(ctx, "a")
  end

  test "a missed reply fails its read, and the ones after it are asked of the next reader", ctx do
    held = Task.async(fn -> read(ctx, "held") end)
    eventually(fn -> asked?(ctx) end)
    reader = one_reader(ctx)
    later = Task.async(fn -> read(ctx, "later") end)
    eventually(fn -> :queue.len(:sys.get_state(reader).waiting) == 1 end)
    assert {id, _from, timer} = :sys.get_state(reader).asked
    assert Process.read_timer(timer) in 1..ctx.opts[:reply_ms]
    ref = Process.monitor(reader)

    log =
      capture_log(fn ->
        send(reader, {:late, id})
        assert {:error, :rpc_timeout} = Task.await(held, @arrival_ms)
        assert_receive {:DOWN, ^ref, :process, ^reader, :normal}, @arrival_ms
      end)

    assert log =~ "Codex ended with a read open: :rpc_timeout"
    assert {:ok, %{"thread" => "later", "start" => 2}} = Task.await(later, @arrival_ms)
  end

  test "a reply is waited for ten seconds where nothing else is said", ctx do
    ctx = %{ctx | opts: Keyword.delete(ctx.opts, :reply_ms)}
    held = Task.async(fn -> read(ctx, "held") end)
    eventually(fn -> asked?(ctx) end)
    assert {_id, _from, timer} = :sys.get_state(one_reader(ctx)).asked
    assert Process.read_timer(timer) in 0..10_000
    let_go(ctx)
    assert {:ok, _} = Task.await(held, @arrival_ms)
  end

  for {thread, reason} <- [
        {"ends", :cli_exited},
        {"asks", :unexpected_request},
        {"garbled", :invalid_vendor_frame},
        {"long", :rpc_limit}
      ] do
    test "#{reason} ends the reader, and the next read starts another", ctx do
      assert {:ok, %{"start" => 1}} = read(ctx, "a")
      capture_log(fn -> assert {:error, unquote(reason)} = read(ctx, unquote(thread)) end)
      assert {:ok, %{"start" => 2}} = read(ctx, "b")
    end
  end

  test "a lost worker ends the reader, and the next read starts both again", ctx do
    assert {:ok, %{"start" => 1}} = read(ctx, "a")
    reader = one_reader(ctx)
    ref = Process.monitor(reader)

    capture_log(fn ->
      {_, 0} = System.cmd("kill", ["-9", "#{WorkerManager.status(ctx.worker).pid}"])
      assert_receive {:DOWN, ^ref, :process, ^reader, :normal}, @arrival_ms
    end)

    assert {:ok, %{"start" => 2}} = read(ctx, "b")
  end

  test "an app-server that does not come up answers every read with why", ctx do
    install(ctx.exe, "#!/bin/sh\nexit 3\n")
    capture_log(fn -> assert {:error, {:start, :cli_exited}} = read(ctx, "a") end)
    gone = Path.join(ctx.home, "gone")

    capture_log(fn ->
      assert {:error, {:start, _why}} = CodexReader.call(gone, "thread/list", %{}, ctx.opts)
    end)
  end

  test "a read while the runtime is down says its worker is unavailable", ctx do
    down = Keyword.put(ctx.opts, :readers, :codex_readers_never_started)
    assert {:error, {:start, :worker_unavailable}} = read(%{ctx | opts: down}, "a")
  end

  test "another home, sign-in, setting or build of the CLI is read by a new app-server", ctx do
    state = ctx.opts[:codex_home]
    File.mkdir_p!(state)
    assert {:ok, %{"start" => 1}} = read(ctx, "a")
    File.write!(Path.join(state, "auth.json"), "{}")
    assert {:ok, %{"start" => 2}} = read(ctx, "a")
    File.write!(Path.join(state, "config.toml"), "")
    assert {:ok, %{"start" => 3}} = read(ctx, "a")
    install(ctx.exe, @script <> "# a later build\n")
    assert {:ok, %{"start" => 4}} = read(ctx, "a")
    other = Keyword.put(ctx.opts, :codex_home, Path.join(ctx.home, "other-state"))
    assert {:ok, %{"start" => 5}} = read(%{ctx | opts: other}, "a")
    # What was read before is still read where it was.
    assert {:ok, %{"start" => 4}} = read(ctx, "b")
  end

  test "a read that finds the sign-in changed leaves the one before it to finish", ctx do
    state = ctx.opts[:codex_home]
    File.mkdir_p!(state)
    held = Task.async(fn -> read(ctx, "held") end)
    eventually(fn -> asked?(ctx) end)
    old = one_reader(ctx)
    ref = Process.monitor(old)
    waiting = Task.async(fn -> read(ctx, "waiting") end)
    eventually(fn -> :queue.len(:sys.get_state(old).waiting) == 1 end)
    File.write!(Path.join(state, "auth.json"), "{}")

    # One reader has the name, and the read behind the slow one goes to it too.
    assert {:ok, %{"start" => 2}} = read(ctx, "a")
    assert {:ok, %{"thread" => "waiting", "start" => 2}} = Task.await(waiting, @arrival_ms)
    assert Process.alive?(old)
    let_go(ctx)
    assert {:ok, %{"thread" => "held", "start" => 1}} = Task.await(held, @arrival_ms)
    assert_receive {:DOWN, ^ref, :process, ^old, :normal}, @arrival_ms
    assert {:ok, %{"start" => 2}} = read(ctx, "b")
  end

  test "a read that waited while the sign-in changed starts a reader that knows it", ctx do
    state = ctx.opts[:codex_home]
    File.mkdir_p!(state)
    held = Task.async(fn -> read(ctx, "held") end)
    eventually(fn -> asked?(ctx) end)
    reader = one_reader(ctx)
    waiting = Task.async(fn -> read(ctx, "waiting") end)
    eventually(fn -> :queue.len(:sys.get_state(reader).waiting) == 1 end)
    File.write!(Path.join(state, "auth.json"), "{}")
    {id, _from, _timer} = :sys.get_state(reader).asked

    capture_log(fn ->
      send(reader, {:late, id})
      assert {:error, :rpc_timeout} = Task.await(held, @arrival_ms)
    end)

    assert {:ok, %{"thread" => "waiting", "start" => 2}} = Task.await(waiting, @arrival_ms)
    assert {:ok, %{"start" => 2}} = read(ctx, "a")
  end

  test "a home that has its reader is read whether or not another could start", ctx do
    assert {:ok, %{"start" => 1}} = read(ctx, "a")
    full = start_supervised!({DynamicSupervisor, strategy: :one_for_one, max_children: 0})
    full = Keyword.put(ctx.opts, :readers, full)
    assert {:ok, %{"start" => 1}} = read(%{ctx | opts: full}, "b")
    other = Keyword.put(full, :codex_home, Path.join(ctx.home, "other-state"))
    assert {:error, {:start, :max_children}} = read(%{ctx | opts: other}, "a")
  end

  # Its close can take seconds, and no read waits for that.
  test "a reader on its way out has given up its name", ctx do
    assert {:ok, %{"start" => 1}} = read(ctx, "a")
    reader = one_reader(ctx)
    {_timer, token} = :sys.get_state(reader).idle
    :ok = :sys.suspend(ctx.worker)
    send(reader, {:idle, token})
    eventually(fn -> Registry.keys(ctx.opts[:active], reader) == [] end)
    assert Process.alive?(reader)
    :ok = :sys.resume(ctx.worker)
    assert {:ok, %{"start" => 2}} = read(ctx, "b")
  end

  # The app-server outlives every one read, so no read's limit may end it.
  test "a reader's app-server runs under no limit of its own", ctx do
    assert {:ok, _} = read(ctx, "a")
    assert [%{limit: nil}] = Map.values(:sys.get_state(ctx.worker).operations)
  end

  defp read(ctx, thread),
    do: CodexReader.call(ctx.exe, "thread/read", %{threadId: thread}, ctx.opts)

  # Replaced whole, as an update does it: the running one keeps its own file.
  defp install(exe, script) do
    File.write!(exe <> ".new", script)
    File.chmod!(exe <> ".new", 0o700)
    File.rename!(exe <> ".new", exe)
  end

  defp starts(ctx),
    do: ctx.home |> Path.join("starts") |> File.read!() |> String.split() |> length()

  defp one_reader(ctx) do
    case DynamicSupervisor.which_children(ctx.opts[:readers]) do
      [{_, reader, _, _}] when is_pid(reader) -> reader
      _ -> nil
    end
  end

  # Whether Codex has a read, and not its greeting, which has no caller.
  defp asked?(ctx) do
    with reader when is_pid(reader) <- one_reader(ctx),
         {_id, from, _timer} when from != nil <- :sys.get_state(reader).asked,
         do: reads(ctx) != [],
         else: (_ -> false)
  end

  # The threads the stand-in was asked for, in order.
  defp reads(ctx) do
    case File.read(Path.join(ctx.home, "reads")) do
      {:ok, reads} -> String.split(reads)
      {:error, :enoent} -> []
    end
  end

  defp let_go(ctx), do: File.write!(Path.join(ctx.home, "let-go"), "")

  # What only another process's state shows, looked at until it holds.
  defp eventually(check, left \\ div(@arrival_ms, 10))
  defp eventually(_check, 0), do: flunk("it never came to hold")

  defp eventually(check, left) do
    check.() || (Process.sleep(10) && eventually(check, left - 1))
  end
end
