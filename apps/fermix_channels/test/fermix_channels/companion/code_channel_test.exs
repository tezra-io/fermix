defmodule FermixChannels.Companion.CodeChannelTest do
  use ExUnit.Case, async: true
  alias FermixChannels.Companion.Endpoint
  alias FermixCore.Coding.Activity
  alias FermixCore.Coding.Alert
  alias FermixCore.Coding.Index
  alias FermixCore.Coding.Service
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodeNotices
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.ParentProcess
  alias FermixTestSupport.SafeRm

  setup ctx do
    home = SafeRm.make_tmp_dir!("companion-code")
    path = Path.join(System.tmp_dir!(), "fermix-code-#{System.unique_integer([:positive])}.sock")

    on_exit(fn ->
      SafeRm.rm(path)
      SafeRm.rm_rf!(home)
    end)

    store = CodingStore.start!()

    repo =
      start_supervised!(
        {Repo,
         name: nil,
         enabled: true,
         database_path: Path.join(home, "memory.db"),
         coding_store: store}
      )

    connections = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    registry = :"code_channel_test_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    test = self()

    scan = fn source, _, _ ->
      send(test, {:scan, source.vendor})
      send(test, {:observed, source})
      {:ok, %{changed: 0, cursor: nil}}
    end

    index =
      start_supervised!(
        {Index,
         name: nil,
         store: store,
         registry: registry,
         watch: fn _ -> {:ok, []} end,
         enabled?: fn -> true end,
         profile_mark: fn _ -> :fixture end,
         scan: scan}
      )

    passive = fn vendor, _ -> %{vendor: vendor, ready: false, state: :unverified} end
    check = fn vendor, _ -> %{vendor: vendor, ready: true, state: :ready, account_id: "work"} end

    original = check

    check = fn vendor, opts ->
      if ctx[:slow] == true and vendor == "codex" do
        send(test, {:started, self()})

        receive do
          :finish -> :ok
        after
          10_000 -> raise "missing release"
        end
      end

      original.(vendor, opts)
    end

    coding = [
      repo: repo,
      index: index,
      registry: registry,
      active: registry,
      passive: passive,
      check: check,
      computer_name: "Studio Mac",
      always_on?: false,
      enabled?: fn -> ctx[:off] != true end
    ]

    pid = if ctx[:descendant], do: ParentProcess.os_pid(), else: String.to_integer(System.pid())

    connection = [
      registry: registry,
      scope: ctx[:scope] || :all,
      daemon_os_pid: pid,
      request_opts: [engine_role: %{role: :primary, primary: nil}],
      primary_epoch: fn -> {:ok, 3} end,
      move_in_progress: fn -> :none end,
      coding: coding
    ]

    opts = [
      name: nil,
      socket_path: path,
      connection_supervisor: connections,
      connection_opts: connection
    ]

    start_supervised!({Endpoint, opts})

    {:ok, socket} =
      :gen_tcp.connect({:local, String.to_charlist(path)}, 0, [
        :binary,
        active: false,
        packet: :line,
        buffer: 131_072
      ])

    on_exit(fn -> :gen_tcp.close(socket) end)
    %{socket: socket, registry: registry, opts: coding, store: store, home: home}
  end

  defp send_request(ctx, event) do
    :ok = :gen_tcp.send(ctx.socket, Jason.encode!(event) <> "\n")
    {:ok, line} = :gen_tcp.recv(ctx.socket, 0, 10_000)
    Jason.decode!(line)
  end

  defp hello(ctx, version \\ 8),
    do:
      send_request(ctx, %{
        type: "client_hello",
        scope: "code",
        coding_v: 1,
        protocol_version: version
      })

  test "a current desktop can discover Code over its owner hello without opening a source", ctx do
    msg = %{
      type: "client_hello",
      protocol_version: 8,
      caps: %{coding: %{version: 1, notices_v: 1}}
    }

    assert %{
             "type" => "server_hello",
             "caps" => %{"coding" => %{"version" => 1, "notices_v" => 1}}
           } = send_request(ctx, msg)

    refute_received {:scan, _}
  end

  for {flag, payload} <- [
        {:ordinary, %{protocol_version: 8}},
        {:older, %{protocol_version: 7, caps: %{coding: %{version: 1}}}},
        {:off, %{protocol_version: 8, caps: %{coding: %{version: 1}}}},
        {:unknown, %{protocol_version: 8, caps: %{coding: %{version: 9}}}}
      ] do
    @tag off: flag == :off
    test "desktop #{flag} chat hello has no unnegotiated Code capability", ctx do
      msg = Map.put(unquote(Macro.escape(payload)), :type, "client_hello")
      assert %{"type" => "server_hello"} = ack = send_request(ctx, msg)
      refute get_in(ack, ["caps", "coding"])
      refute_received {:scan, _}
    end
  end

  @tag off: true
  test "an owner cannot bypass the global operator switch through a direct Code stream", ctx do
    assert %{"type" => "error"} = hello(ctx)
    refute_received {:scan, _}
  end

  test "a Code subscriber has a bounded outbound queue and a safe remediation message", ctx do
    %{"targets" => [target]} = hello(ctx)
    [{connection, _}] = Registry.lookup(ctx.registry, {:code, "main"})
    socket = :sys.get_state(connection).socket

    assert {:ok, [high_watermark: 1_048_576, low_watermark: 131_072]} =
             :inet.getopts(socket, [:high_watermark, :low_watermark])

    req = %{
      type: "coding_list",
      coding_v: 1,
      request_id: "restricted",
      executor_id: target["executor_id"],
      binding_revision: target["binding_revision"]
    }

    assert %{"code" => "continue_required", "message" => why} = send_request(ctx, req)
    assert why =~ "Continue"
    refute why =~ ctx.home
  end

  test "a late open never reattaches a closed reader or bypasses the eight-follow bound", ctx do
    %{"targets" => [target], "action_window" => window} = hello(ctx)
    host = target["executor_id"]

    req = %{
      type: "coding_continue",
      request_id: "go",
      action_window: window,
      expected_rev: 0,
      coding_v: 1,
      executor_id: host,
      binding_revision: target["binding_revision"]
    }

    assert %{"type" => "coding_result"} = send_request(ctx, req)
    [{connection, _}] = Registry.lookup(ctx.registry, {:code, "main"})
    slow = make_ref()
    # Deliver the task result ourselves after the close, in the opposite
    # order from the requests. No race against a worker or a timer.
    :sys.replace_state(connection, fn state ->
      opened = MapSet.new(for i <- 1..7, do: {host, "t#{i}"})

      pending = %{
        "type" => "coding_open",
        "request_id" => "pending",
        "executor_id" => host,
        "task_id" => "t8"
      }

      state |> put_in([:code, :opened], opened) |> put_in([:code, :pending, slow], pending)
    end)

    base = Map.take(req, [:coding_v, :executor_id, :binding_revision])
    open = Map.merge(base, %{type: "coding_open", task_id: "t9", request_id: "extra"})
    assert %{"code" => "too_many_followed"} = send_request(ctx, open)
    close = Map.merge(base, %{type: "coding_close", task_id: "t8", request_id: "close"})
    assert %{"type" => "coding_result"} = send_request(ctx, close)
    send(connection, {slow, {:ok, %{task_id: "t8", title: "private"}}})
    assert {:ok, line} = :gen_tcp.recv(ctx.socket, 0, 10_000)
    assert %{"request_id" => "pending", "code" => "detached"} = Jason.decode!(line)
    refute line =~ "private"
    refute MapSet.member?(:sys.get_state(connection).code.opened, {host, "t8"})
  end

  test "negotiated alerts reach a desktop socket and one presentation does not drain the inbox",
       ctx do
    hello =
      send_request(ctx, %{
        type: "client_hello",
        scope: "code",
        protocol_version: 8,
        coding_v: 1,
        notices_v: 1
      })

    assert hello["notices_v"] == 1
    [target] = hello["targets"]

    base = %{
      coding_v: 1,
      executor_id: target["executor_id"],
      binding_revision: target["binding_revision"]
    }

    action = Map.merge(base, %{expected_rev: 0, action_window: hello["action_window"]})

    assert %{"type" => "coding_result"} =
             send_request(
               ctx,
               Map.merge(action, %{type: "coding_continue", request_id: "connect"})
             )

    repo = ctx.opts[:repo]
    assert {:ok, home} = Repo.coding(:home_id, server: repo)
    s = %{repo: repo, owner: "main", home: home, executor_id: base.executor_id}
    :ok = CodeNotices.publish(s, 1)
    assert {:ok, [d]} = Repo.coding({:delivery, {:claim, 1000, 1}}, server: repo)
    opts = Keyword.merge(ctx.opts, epoch: 3, clock: fn -> 1001 end)
    assert :ok = Alert.deliver(d, opts)
    assert {:ok, line} = :gen_tcp.recv(ctx.socket, 0, 10_000)
    assert %{"type" => "coding_notice", "notice_id" => id, "revision" => 1} = Jason.decode!(line)

    mark =
      Map.merge(action, %{
        expected_rev: 1,
        notice_id: id,
        request_id: "seen",
        type: "coding_presented"
      })

    assert %{"result" => %{"presented" => true}} = send_request(ctx, mark)

    assert %{"result" => %{"unread" => 1, "notice_cursor" => 1}} =
             send_request(ctx, Map.merge(base, %{request_id: "recover", type: "coding_inbox"}))

    :ok =
      :gen_tcp.send(
        ctx.socket,
        Jason.encode!(%{mark | request_id: "read", type: "coding_read"}) <> "\n"
      )

    events =
      for _ <- 1..2 do
        assert {:ok, data} = :gen_tcp.recv(ctx.socket, 0, 10_000)
        Jason.decode!(data)
      end

    assert Enum.any?(
             events,
             &match?(%{"type" => "coding_inbox_changed", "notice_cursor" => 2}, &1)
           )

    assert Enum.any?(events, &match?(%{"result" => %{"read_revision" => 1}}, &1))
  end

  test "a real Code socket reads no chat, subscribes before scanning and stays read only until Continue",
       ctx do
    assert %{"type" => "coding_hello", "targets" => [target], "action_window" => window} =
             hello(ctx)

    assert target["name"] == "Studio Mac"
    refute target["continued"]
    assert Registry.lookup(ctx.registry, "main") == []

    read = %{
      type: "coding_list",
      coding_v: 1,
      request_id: "r1",
      executor_id: target["executor_id"],
      binding_revision: target["binding_revision"]
    }

    assert %{"type" => "coding_error", "code" => "continue_required"} = send_request(ctx, read)
    refute_received {:scan, _}

    first =
      Map.merge(read, %{
        type: "coding_continue",
        request_id: "r2",
        expected_rev: 0,
        action_window: window
      })

    assert %{"type" => "coding_result", "result" => %{"continued" => true}} =
             send_request(ctx, first)

    assert_receive {:scan, "codex"}
    assert_receive {:scan, "claude"}
    assert %{"type" => "coding_result", "result" => %{"rows" => []}} = send_request(ctx, read)

    assert %{"type" => "coding_error"} =
             send_request(ctx, %{type: "msg", client_msg_id: "chat1", text: "start"})

    assert {:error, :closed} = :gen_tcp.recv(ctx.socket, 0, 10_000)
  end

  test "an active list receives only changed rows and resumes with the same cursor", ctx do
    assert %{"targets" => [target], "action_window" => window} = hello(ctx)
    host = target["executor_id"]
    base = %{coding_v: 1, executor_id: host, binding_revision: target["binding_revision"]}

    grant =
      Map.merge(base, %{
        type: "coding_continue",
        request_id: "r1",
        expected_rev: 0,
        action_window: window
      })

    assert %{"type" => "coding_result"} = send_request(ctx, grant)
    assert_receive {:observed, %{vendor: "codex"} = source}

    assert %{"result" => %{"change_cursor" => start, "rows" => []}} =
             send_request(ctx, Map.merge(base, %{type: "coding_list", request_id: "r2"}))

    row = %{
      native_id: "native_secret",
      folder_id: "checkout",
      root: ctx.home,
      cwd: ctx.home,
      updated_at: 100,
      source: "cli",
      agent: "codex",
      title: "New task",
      holder: "external"
    }

    assert {:ok, 1} =
             MachineStore.operation({:catalog, {:delta, source, [row]}}, server: ctx.store)

    :ok = Activity.signal(ctx.opts, {:index, source.home, source.owner}, {:coding_index, host})
    assert {:ok, line} = :gen_tcp.recv(ctx.socket, 0, 10_000)

    assert %{
             "type" => "coding_rows",
             "executor_id" => ^host,
             "change_cursor" => next,
             "rows" => [%{"task_id" => task, "revision" => 1, "title" => "New task"}],
             "more" => false
           } = Jason.decode!(line)

    refute line =~ "native_secret"
    refute line =~ ctx.home
    assert next != start

    assert %{"result" => %{"change_cursor" => ^next, "rows" => [%{"task_id" => ^task}]}} =
             send_request(
               ctx,
               Map.merge(base, %{type: "coding_changes", cursor: start, request_id: "recovery"})
             )

    assert %{"result" => %{"rows" => [], "removed" => []}} =
             send_request(
               ctx,
               Map.merge(base, %{type: "coding_changes", cursor: next, request_id: "caught_up"})
             )

    assert :ok = Index.revoke(source, ctx.opts[:index])
    assert {:ok, updated} = :gen_tcp.recv(ctx.socket, 0, 10_000)

    assert %{"type" => "coding_changed", "executor_id" => ^host, "resync" => true} =
             Jason.decode!(updated)

    refute updated =~ "New task"

    assert %{"type" => "coding_error", "code" => "stale_page"} =
             send_request(
               ctx,
               Map.merge(base, %{type: "coding_changes", cursor: next, request_id: "stale"})
             )
  end

  @tag slow: true
  test "an answer from a slow check is withheld after revocation", ctx do
    %{"targets" => [target], "action_window" => window} = hello(ctx)

    msg = %{
      type: "coding_continue",
      coding_v: 1,
      request_id: "slow",
      executor_id: target["executor_id"],
      binding_revision: 3,
      action_window: window,
      expected_rev: 0
    }

    :ok = :gen_tcp.send(ctx.socket, [Jason.encode!(msg), "\n"])
    assert_receive {:started, pid}, 10_000

    identity = %{
      device: "local_desktop",
      client: :desktop,
      role: :primary,
      caller: :independent,
      owner: "main"
    }

    assert {:ok, scope, _} = Service.open(identity, [epoch: 3] ++ ctx.opts)
    assert :ok = Service.revoke(scope)
    send(pid, :finish)
    assert {:ok, line} = :gen_tcp.recv(ctx.socket, 0, 10_000)
    assert %{"type" => "coding_error", "code" => "not_authorized"} = Jason.decode!(line)
  end

  @tag scope: :lists
  test "an unlabelled phone channel cannot escalate to Code", ctx do
    assert %{"type" => "error"} = hello(ctx)
    refute_received {:scan, _}
  end

  @tag descendant: true
  test "a command the daemon launched cannot open Code", ctx do
    assert %{"type" => "error"} = hello(ctx)
    refute_received {:scan, _}
  end

  test "an older version cannot select the scope", ctx do
    assert %{"type" => "error"} = hello(ctx, 7)
    refute_received {:scan, _}
  end
end
