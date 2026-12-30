defmodule FermixChannels.Companion.ConnectionDictationTest do
  @moduledoc """
  Live dictation, companion protocol 9, and the connection a client can have
  opened ahead of one, protocol 10, end to end over a real 0600 Unix
  socket: the connection, the dictation's own process and the real stream
  session, with a scripted vendor at the far end. The owner's connection
  dictates, one at a time, and so does a phone's list channel, and no other
  may; the chat on the same connection waits for no provider, and a dictation
  for no page of the chat's.

  Every wait is for an event, and what is stalled is let go only by the test.
  """
  # async: false: the scripted vendor reports to one registered name.
  use ExUnit.Case, async: false

  alias FermixChannels.Channels.Companion
  alias FermixChannels.Companion.Endpoint
  alias FermixChannels.Mobile.RequestCoordinator
  alias FermixCore.Companion.Timeline
  alias FermixCore.Memory.Repo
  alias FermixCore.Transcription.OpenAI
  alias FermixTestSupport.ParentProcess
  alias FermixTestSupport.VendorSocket

  @moduletag :capture_log

  # A line's arrival over the socket on a loaded runner.
  @arrival_ms 10_000
  @event "conversation.item.input_audio_transcription."
  @second Base.encode64(:binary.copy(<<0, 0>>, 16_000))

  defmodule GatewayStub do
    def ingest([message], opts) do
      send(Keyword.fetch!(opts, :agent_server), {:gateway_ingest, message})
      :ok
    end
  end

  # The real timeline, which says when it is asked for a page and reads it only
  # when the test lets it.
  defmodule GatedStore do
    def history_page(profile, opts) do
      {test, opts} = Keyword.pop!(opts, :gate)
      send(test, {:page_asked, self()})

      receive do
        :read_page -> Timeline.history_page(profile, opts)
      after
        10_000 -> raise "the test never let the page be read"
      end
    end
  end

  setup do
    VendorSocket.observe!()
    test_pid = self()
    unique = System.unique_integer([:positive])
    dir = FermixTestSupport.SafeRm.make_tmp_dir!("companion-dictation")
    repo = :"companion_dictation_repo_#{unique}"
    registry = :"companion_dictation_registry_#{unique}"
    connections = :"companion_dictation_sup_#{unique}"
    socket_path = Path.join(System.tmp_dir!(), "fermix-cdict-#{unique}.sock")

    on_exit(fn ->
      FermixTestSupport.SafeRm.rm_rf!(dir)
      FermixTestSupport.SafeRm.rm(socket_path)
    end)

    queue_owner = start_supervised!({Task, fn -> forward(test_pid) end}, id: :queue_owner)

    start_supervised!(
      {Repo, name: repo, enabled: true, database_path: Path.join(dir, "memory.db")}
    )

    start_supervised!({Registry, keys: :duplicate, name: registry})
    store_opts = [repo: repo, agent_id: "agent-d", owner_id: "owner-d"]

    coordinator =
      start_supervised!(
        {RequestCoordinator,
         name: nil,
         boot_epoch: "boot-dictation",
         store_opts: [transport: "companion"] ++ store_opts,
         recover?: false}
      )

    start_supervised!(
      Supervisor.child_spec({DynamicSupervisor, name: connections, strategy: :one_for_one},
        id: connections
      )
    )

    endpoint_opts = [
      name: :"companion_dictation_endpoint_#{unique}",
      socket_path: socket_path,
      max_clients: 4,
      connection_supervisor: connections,
      connection_opts: [
        registry: registry,
        status_watch: nil,
        dictation_opts: [stream: stream(VendorSocket)],
        request_opts: [
          store_opts: store_opts,
          request_coordinator: coordinator,
          gateway: GatewayStub,
          agent_server: queue_owner,
          settlement_owner: queue_owner,
          engine_role: %{role: :primary, primary: nil}
        ],
        primary_epoch: fn -> {:ok, 2} end
      ]
    ]

    start_supervised!({Endpoint, endpoint_opts})

    %{
      endpoint_opts: endpoint_opts,
      connections: connections,
      socket_path: socket_path,
      registry: registry,
      store_opts: store_opts
    }
  end

  describe "one dictation" do
    test "is started, heard as it is spoken, settled and ended", ctx do
      client = hello(ctx)
      line = dictate(client, "d1")

      send_line(client, audio("d1"))
      vendor(line, "delta", "Tell Ana")
      assert recv(client) == text("d1", "Tell Ana")
      vendor(line, "delta", " I am late")
      assert recv(client) == text("d1", "Tell Ana I am late")

      send_line(client, %{"type" => "dictation_finish", "dictation_id" => "d1"})
      await_commit(line)
      vendor(line, "completed", "Tell Anna I’m late.")
      assert recv(client) == text("d1", "Tell Anna I’m late.")

      assert recv(client) == %{
               "type" => "dictation_ended",
               "dictation_id" => "d1",
               "reason" => "done"
             }

      # Nothing is kept of it: the next one starts.
      _line = dictate(client, "d2")
    end

    test "a second start is ended busy, and the first goes on", ctx do
      client = hello(ctx)
      line = dictate(client, "d1")
      send_line(client, start("d2"))

      assert recv(client) == %{
               "type" => "dictation_ended",
               "dictation_id" => "d2",
               "reason" => "busy",
               "message" => "Dictation is already on. Stop it before starting again."
             }

      vendor(line, "delta", "still here")
      assert recv(client) == text("d1", "still here")
    end

    test "events for one that is not running, and a start sent again, change nothing", ctx do
      client = hello(ctx)
      for event <- strays("gone"), do: send_line(client, event)
      assert_nothing_said(client)

      line = dictate(client, "d1")
      for event <- [start("d1") | strays("gone")], do: send_line(client, event)
      assert_nothing_said(client)
      vendor(line, "delta", "still here")
      assert recv(client) == text("d1", "still here")
      refute_received {:vendor_dial, _session, _ref, _url, _headers}
    end

    test "a cancelled one says nothing more, and another starts at once", ctx do
      client = hello(ctx)
      line = dictate(client, "d1")
      stream = Process.monitor(line.session)
      %{dictation: %{pid: cancelled}} = :sys.get_state(connection(ctx))

      send_line(client, %{"type" => "dictation_cancel", "dictation_id" => "d1"})
      next = dictate(client, "d2")
      assert_receive {:DOWN, ^stream, :process, _session, _reason}, @arrival_ms

      # What it had already sent when it was cancelled is not written.
      late = %{"t" => "dictation_text", "dictation_id" => "d1", "text" => "late"}
      send(connection(ctx), {:companion_dictation, cancelled, late})
      vendor(next, "delta", "again")
      assert recv(client) == text("d2", "again")
    end

    test "one that crashed is ended, and another can start", ctx do
      client = hello(ctx)
      _line = dictate(client, "d1")
      Process.exit(:sys.get_state(connection(ctx)).dictation.pid, :kill)

      assert recv(client) == %{
               "type" => "dictation_ended",
               "dictation_id" => "d1",
               "reason" => "failed",
               "message" => "Dictation stopped unexpectedly. Try again."
             }

      _line = dictate(client, "d2")
    end

    test "ends with its connection, and the provider's stream with it", ctx do
      client = hello(ctx)
      line = dictate(client, "d1")
      %{dictation: %{pid: dictation}} = :sys.get_state(connection(ctx))
      monitors = for pid <- [dictation, line.session], do: Process.monitor(pid)
      :ok = :gen_tcp.close(client)
      for ref <- monitors, do: assert_receive({:DOWN, ^ref, :process, _pid, _reason}, @arrival_ms)
    end
  end

  # What the process that awaits a dictation does with its connection to the
  # provider is `EarlyDictationTest`'s.
  describe "a dictation that may be near" do
    test "finds its provider connected, and the client is told nothing until it starts", ctx do
      client = hello(ctx, 10)
      send_line(client, prepare())
      line = VendorSocket.accept()
      assert_nothing_said(client)
      assert %{dictation: nil, dictated?: false} = :sys.get_state(connection(ctx))

      assert_started(client, "d1")
      send_line(client, audio("d1"))
      vendor(line, "delta", "Tell Ana")
      assert recv(client) == text("d1", "Tell Ana")
      send_line(client, %{"type" => "dictation_finish", "dictation_id" => "d1"})
      await_commit(line)
      vendor(line, "completed", "Tell Anna.")
      assert recv(client) == text("d1", "Tell Anna.")
      assert %{"type" => "dictation_ended", "reason" => "done"} = recv(client)
      refute_received {:vendor_dial, _session, _ref, _url, _headers}

      # That one is used up. The next has to be asked for.
      send_line(client, prepare())
      _line = VendorSocket.accept()
      assert_started(client, "d2")
    end

    test "is awaited by one process a connection, however often it is said", ctx do
      client = hello(ctx, 10)
      send_line(client, prepare())
      line = VendorSocket.accept()
      %{awaiting_dictation: awaiting} = :sys.get_state(connection(ctx))
      for _again <- 1..3, do: send_line(client, prepare())
      assert_nothing_said(client)

      assert %{awaiting_dictation: ^awaiting} = :sys.get_state(connection(ctx))
      assert %{session: session, opening: nil} = :sys.get_state(awaiting.pid)
      assert session == line.session
    end

    test "and then no longer is, lets the connection go, and starts as it always did", ctx do
      client = hello(ctx, 10)
      # There is nothing to let go yet.
      send_line(client, release())
      send_line(client, prepare())
      line = VendorSocket.accept()
      stream = Process.monitor(line.session)
      send_line(client, release())
      assert_receive {:DOWN, ^stream, :process, _session, _reason}, @arrival_ms
      assert_nothing_said(client)
      _line = dictate(client, "d1")
    end

    test "changes nothing of one that runs", ctx do
      client = hello(ctx, 10)
      line = dictate(client, "d1")
      for event <- [prepare(), release()], do: send_line(client, event)
      assert_nothing_said(client)
      assert %{awaiting_dictation: nil} = :sys.get_state(connection(ctx))
      vendor(line, "delta", "still here")
      assert recv(client) == text("d1", "still here")
    end

    test "starts all the same when the process that awaited it crashed", ctx do
      client = hello(ctx, 10)
      send_line(client, prepare())
      _line = VendorSocket.accept()
      %{awaiting_dictation: %{pid: awaiting}} = :sys.get_state(connection(ctx))
      gone = Process.monitor(awaiting)
      Process.exit(awaiting, :kill)
      assert_receive {:DOWN, ^gone, :process, _pid, _reason}, @arrival_ms
      assert_nothing_said(client)
      _line = dictate(client, "d1")
    end

    test "is over with its connection, and so is the provider's", ctx do
      client = hello(ctx, 10)
      send_line(client, prepare())
      line = VendorSocket.accept()
      %{awaiting_dictation: %{pid: awaiting}} = :sys.get_state(connection(ctx))
      monitors = for pid <- [awaiting, line.session], do: Process.monitor(pid)
      :ok = :gen_tcp.close(client)
      for ref <- monitors, do: assert_receive({:DOWN, ^ref, :process, _pid, _reason}, @arrival_ms)
    end
  end

  describe "who may dictate" do
    test "one older than version 10 is refused what it brought, wherever it is", ctx do
      for scope <- [[], [scope: :lists, made_via: "phone"]] do
        restart_endpoint(ctx, scope)

        for version <- [7, 8, 9],
            event <- [prepare(), release()],
            do: assert_refused(hello(ctx, version), event)
      end
    end

    test "a phone's list channel can have its dictation made ready, from version 10", ctx do
      restart_endpoint(ctx, scope: :lists, made_via: "phone")
      client = hello(ctx, 10)
      send_line(client, prepare())
      line = VendorSocket.accept()
      assert_started(client, "d1")
      vendor(line, "delta", "Tell Ana")
      assert recv(client) == text("d1", "Tell Ana")
    end

    test "an older client is refused every event of it", ctx do
      for version <- [7, 8], event <- [start("d1") | strays("d1")] do
        assert_refused(hello(ctx, version), event)
      end
    end

    test "a connection the daemon started is refused, on a phone's list channel too", ctx do
      for scope <- [[], [scope: :lists, made_via: "phone"]] do
        restart_endpoint(ctx, [daemon_os_pid: ParentProcess.os_pid()] ++ scope)
        for event <- [start("d1") | strays("d1")], do: assert_refused(hello(ctx), event)
        for event <- [prepare(), release()], do: assert_refused(hello(ctx, 10), event)
      end
    end

    test "a phone's list channel dictates, from version 9", ctx do
      restart_endpoint(ctx, scope: :lists, made_via: "phone")

      for version <- [7, 8], event <- [start("d1") | strays("d1")] do
        assert_refused(hello(ctx, version), event)
      end

      client = hello(ctx)
      line = dictate(client, "d1")
      send_line(client, audio("d1"))
      vendor(line, "delta", "Tell Ana")
      assert recv(client) == text("d1", "Tell Ana")
      send_line(client, %{"type" => "dictation_finish", "dictation_id" => "d1"})
      await_commit(line)
      vendor(line, "completed", "Tell Anna.")
      assert recv(client) == text("d1", "Tell Anna.")
      assert %{"type" => "dictation_ended", "reason" => "done"} = recv(client)
    end

    # The home is elsewhere, and so are its key and its settings.
    test "an engine in the device role ends it with the sentence that refuses a write", ctx do
      role = %{role: :device, primary: "aws i-0f3b1c"}
      restart_endpoint(ctx, request_opts: [engine_role: role])
      client = hello(ctx, 10)
      # Never answered, so not refused either.
      for event <- [prepare(), release()], do: send_line(client, event)
      for event <- [start("d1") | strays("d1")], do: send_line(client, event)

      assert recv(client) == %{
               "type" => "dictation_ended",
               "dictation_id" => "d1",
               "reason" => "failed",
               "message" => "This engine runs in the device role; the primary is aws i-0f3b1c."
             }

      send_line(client, start("d2"))
      assert %{"type" => "dictation_ended", "dictation_id" => "d2"} = recv(client)
      assert %{awaiting_dictation: nil} = :sys.get_state(connection(ctx))
      refute_received {:vendor_dial, _session, _ref, _url, _headers}
    end
  end

  describe "the chat beside it" do
    # The provider is never let go before the chat has been answered.
    test "is served while the provider does not answer, and while it takes no sound", ctx do
      restart_endpoint(ctx, dictation_opts: [stream: stream(VendorSocket.Wedged)])
      append_rows(ctx, 40)
      client = hello(ctx)
      send_line(client, start("d1"))
      assert %{"type" => "dictation_started"} = recv(client)
      {session, ref, _url, _headers} = VendorSocket.dialled()

      speak(client, "d1", 5)
      assert_chat_served(ctx, client, "m1")

      # Connected now, and it acknowledges nothing it is sent.
      send(session, {ref, :open})
      assert_receive {:vendor_open, ^ref, _socket}, @arrival_ms
      speak(client, "d1", 5)
      assert_chat_served(ctx, client, "m2")

      assert %{phase: :streaming, outbox: %{buffer_bytes: held}} = :sys.get_state(session)
      assert held > 0, "the provider took the sound, so nothing was stalled"
      assert %{dictation: %{id: "d1"}} = :sys.get_state(connection(ctx))
    end

    test "does not hold up the words while it reads and writes large pages", ctx do
      restart_endpoint(ctx, &gate_pages(&1, self()))
      append_rows(ctx, 40)
      client = hello(ctx)
      line = dictate(client, "d1")
      %{dictation: %{pid: dictation}} = :sys.get_state(connection(ctx))

      for {words, said} <- [{"one", "one"}, {" two", "one two"}, {" three", "one two three"}] do
        send_line(client, pull(40))
        assert_receive {:page_asked, connection}, @arrival_ms

        # The connection is inside the page's read, and the words are heard.
        vendor(line, "delta", words)
        _stream = :sys.get_state(line.session)
        assert %{text: ^said} = :sys.get_state(dictation)

        send(connection, :read_page)
        assert %{"type" => "history_page"} = page = recv(client)
        assert byte_size(Jason.encode!(page)) > 50_000
        assert recv(client) == text("d1", said)
      end
    end

    test "can be another connection's, with nothing asked of the one that dictates", ctx do
      append_rows(ctx, 3)
      chat = hello(ctx)
      dictating = hello(ctx)
      line = dictate(dictating, "d1")
      # One a connection, not one a home.
      other = dictate(chat, "d1")

      vendor(line, "delta", "here")
      assert recv(dictating) == text("d1", "here")
      vendor(other, "delta", "there")
      assert recv(chat) == text("d1", "there")

      send_line(chat, pull(3))
      assert %{"type" => "history_page"} = recv(chat)
    end
  end

  test "a crash report of a connection that dictated shows none of it", ctx do
    client = hello(ctx)
    connection = connection(ctx)
    assert shown(connection) =~ "primary_epoch"

    _line = dictate(client, "d1")
    refute shown(connection) =~ "primary_epoch"

    # Sound may still be on its way when a dictation is over.
    send_line(client, %{"type" => "dictation_cancel", "dictation_id" => "d1"})
    assert_nothing_said(client)
    refute shown(connection) =~ "primary_epoch"
  end

  defp stream(socket_mod), do: [backend: OpenAI, api_key: "sk-test", socket_mod: socket_mod]

  defp shown(connection), do: inspect(:sys.get_status(connection), limit: :infinity)

  defp gate_pages(connection_opts, test) do
    Keyword.update!(connection_opts, :request_opts, fn request_opts ->
      request_opts
      |> Keyword.put(:store, GatedStore)
      |> Keyword.update!(:store_opts, &([gate: test] ++ &1))
    end)
  end

  defp restart_endpoint(ctx, change) do
    :ok = stop_supervised(Endpoint)

    opts =
      Keyword.update!(ctx.endpoint_opts, :connection_opts, fn opts ->
        if is_function(change), do: change.(opts), else: Keyword.merge(opts, change)
      end)

    start_supervised!({Endpoint, opts})
  end

  defp connection(ctx) do
    [{_id, connection, _type, _modules}] = DynamicSupervisor.which_children(ctx.connections)
    connection
  end

  # A dictation under way, its provider connected.
  defp dictate(client, id) do
    assert_started(client, id)
    VendorSocket.accept()
  end

  defp assert_started(client, id) do
    send_line(client, start(id))

    assert recv(client) == %{
             "type" => "dictation_started",
             "dictation_id" => id,
             "provider" => "OpenAI"
           }
  end

  defp start(id), do: %{"type" => "dictation_start", "dictation_id" => id}
  defp prepare, do: %{"type" => "dictation_prepare"}
  defp release, do: %{"type" => "dictation_release"}
  defp audio(id), do: %{"type" => "dictation_audio", "dictation_id" => id, "audio" => @second}

  defp strays(id) do
    [audio(id)] ++
      for type <- ["dictation_finish", "dictation_cancel"],
          do: %{"type" => type, "dictation_id" => id}
  end

  defp speak(client, id, seconds),
    do: for(_second <- 1..seconds, do: send_line(client, audio(id)))

  defp text(id, text),
    do: %{"type" => "dictation_text", "dictation_id" => id, "text" => text}

  defp vendor(line, "delta", words),
    do: VendorSocket.says(line, %{type: @event <> "delta", item_id: "i", delta: words})

  defp vendor(line, "completed", words),
    do: VendorSocket.says(line, %{type: @event <> "completed", item_id: "i", transcript: words})

  defp await_commit(line) do
    case VendorSocket.next_heard(line) do
      {:text, payload} ->
        if Jason.decode!(payload)["type"] != "input_audio_buffer.commit", do: await_commit(line)

      {:audio_text, _payload} ->
        await_commit(line)
    end
  end

  # A page of history, a message taken, and a reply: the chat's own traffic.
  defp assert_chat_served(ctx, client, id) do
    send_line(client, pull(40))
    assert %{"type" => "history_page", "messages" => [_ | _]} = recv(client)

    send_line(client, %{
      "type" => "msg",
      "client_msg_id" => id,
      "profile_id" => "main",
      "text" => "hello",
      "attach_ids" => []
    })

    accepted!(client, id)
    assert_receive {:gateway_ingest, _message}, @arrival_ms

    reply = %{"t" => "text_done", "turn_id" => id, "server_seq" => 900, "text" => "The answer"}
    :ok = Companion.broadcast("main", reply, ctx.registry)
    assert %{"type" => "text_done", "text" => "The answer"} = recv(client)
  end

  # The message is taken and its row announced, in either order.
  defp accepted!(client, id) do
    said = Enum.sort_by([recv(client), recv(client)], & &1["type"])

    assert [
             %{"type" => "accepted", "client_msg_id" => ^id},
             %{"type" => "row", "client_msg_id" => ^id}
           ] = said
  end

  defp pull(limit),
    do: %{"type" => "history_pull", "profile_id" => "main", "after_seq" => 0, "limit" => limit}

  # Rows whose page fills the most one page may hold.
  defp append_rows(ctx, count) do
    for index <- 1..count do
      row = %{role: "assistant", content: "row #{index} " <> String.duplicate("a", 4_000)}
      assert {:ok, _row} = Timeline.append("main", row, ctx.store_opts)
    end
  end

  # The next thing said is the answer to what was asked last.
  defp assert_nothing_said(client) do
    send_line(client, pull(1))
    assert %{"type" => "history_page"} = recv(client)
  end

  defp assert_refused(client, %{"type" => type} = event) do
    send_line(client, event)

    assert recv(client) == %{"type" => "error", "reason" => "unknown_event", "event" => type}
    assert :gen_tcp.recv(client, 0, @arrival_ms) == {:error, :closed}
  end

  defp forward(test_pid) do
    receive do
      message -> send(test_pid, message)
    end

    forward(test_pid)
  end

  defp hello(ctx, version \\ 9) do
    {:ok, client} =
      :gen_tcp.connect({:local, String.to_charlist(ctx.socket_path)}, 0, [
        :binary,
        active: false,
        packet: :line,
        buffer: 128 * 1_024
      ])

    send_line(client, %{"type" => "client_hello", "protocol_version" => version})
    assert %{"type" => "server_hello"} = recv(client)
    client
  end

  defp send_line(socket, map), do: :ok = :gen_tcp.send(socket, Jason.encode!(map) <> "\n")

  defp recv(socket) do
    {:ok, line} = :gen_tcp.recv(socket, 0, @arrival_ms)
    Jason.decode!(line)
  end
end
