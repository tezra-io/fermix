defmodule FermixChannels.Companion.ConnectionTest do
  # End to end over a real 0600 Unix socket: the endpoint, a connection, the
  # shared request path, the request coordinator and the companion timeline on
  # a throwaway repo. Only the Gateway and the Queue are stand-ins.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixChannels.Channels.Companion
  alias FermixChannels.Companion.Approvals
  alias FermixChannels.Companion.Connection
  alias FermixChannels.Companion.Endpoint
  alias FermixChannels.Companion.Output
  alias FermixChannels.Gateway.Commands.Registry, as: CommandRegistry
  alias FermixChannels.Mobile.RequestCoordinator
  alias FermixCore.Agents.TurnRunner
  alias FermixCore.Companion.Timeline
  alias FermixCore.Home.StatusWatch
  alias FermixCore.Memory.Repo
  alias FermixCore.ReplyBlocks
  alias FermixTestSupport.ParentProcess

  @voice_ref "9879f6d3c9efefe8c4f4aabe9d3269762264be52794e96f62ab8ffa53b7fadec"

  # A line's arrival over the socket on a loaded runner. On Linux the
  # connection reads every process's /proc stat to place its peer before it
  # answers the hello, and those reads queue behind every other test's files.
  @arrival_ms 10_000

  defmodule GatewayStub do
    def ingest([message], opts) do
      send(Keyword.fetch!(opts, :agent_server), {:gateway_ingest, message, opts})
      :ok
    end
  end

  # Stands in for `Companion.Turns`, the settlement owner: every request
  # became a turn except an `inline-` one, which the gateway answered itself
  # and which this settles, as Turns does, then reports; each cancel is
  # reported too.
  defmodule TurnsStub do
    use GenServer

    def start_link(test_pid), do: GenServer.start_link(__MODULE__, test_pid)

    @impl true
    def init(test_pid), do: {:ok, test_pid}

    @impl true
    def handle_call({:cancel, profile, client_msg_id}, _from, test_pid) do
      send(test_pid, {:turns_cancel, profile, client_msg_id})
      {:reply, :ok, test_pid}
    end

    @impl true
    def handle_cast(
          {:settle_unless_handed_off, {_profile, id}, _attempt, %{settle: settle}},
          test_pid
        ) do
      if String.starts_with?(id, "inline-"), do: send(test_pid, {:settled_inline, id, settle.()})
      {:noreply, test_pid}
    end
  end

  # Stands in for `Companion.MediaGrants` through the same three functions:
  # each grant and release is reported to the test, and a grant answers what
  # the test scripted.
  defmodule GrantsDouble do
    use Agent

    def start_link({test_pid, answer}), do: Agent.start_link(fn -> {test_pid, answer} end)

    def answer(server, answer),
      do: Agent.update(server, fn {test_pid, _answer} -> {test_pid, answer} end)

    def grant(server, media, holder) do
      {test_pid, answer} = Agent.get(server, & &1)
      send(test_pid, {:granted, media, holder})
      answer.(media)
    end

    def release(server, ref, holder) do
      {test_pid, _answer} = Agent.get(server, & &1)
      send(test_pid, {:released, ref, holder})
      :ok
    end
  end

  # Reads a page, then announces a later row the way a turn's end does, inside
  # the window between the read and the page reaching the socket.
  defmodule AnnouncingStore do
    def history_page(profile, opts) do
      {registry, opts} = Keyword.pop!(opts, :announce_registry)
      page = Timeline.history_page(profile, opts)
      late = %{"t" => "text_done", "turn_id" => "turn-late", "server_seq" => 99, "text" => "late"}
      :ok = Companion.broadcast(profile, late, registry)
      page
    end
  end

  setup do
    test_pid = self()
    unique = System.unique_integer([:positive])
    dir = FermixTestSupport.SafeRm.make_tmp_dir!("companion-conn")
    db_path = Path.join(dir, "memory.db")
    repo = :"companion_conn_repo_#{unique}"
    registry = :"companion_conn_registry_#{unique}"
    connections = :"companion_conn_sup_#{unique}"
    # A socket address is short: it lives directly under the temp root.
    socket_path = Path.join(System.tmp_dir!(), "fermix-companion-#{unique}.sock")

    on_exit(fn ->
      FermixTestSupport.SafeRm.rm_rf!(dir)
      FermixTestSupport.SafeRm.rm(socket_path)
    end)

    # The stand-in queue a turn's settlement is handed to. Started first so it
    # outlives the coordinator fencing on it: a test's end is not a dead queue.
    queue_owner = start_supervised!({Task, fn -> forward(test_pid) end}, id: :queue_owner)

    start_supervised!({Repo, name: repo, enabled: true, database_path: db_path})
    start_supervised!({Registry, keys: :duplicate, name: registry})
    store_opts = [repo: repo, agent_id: "agent-c", owner_id: "owner-c"]

    coordinator =
      start_supervised!(
        {RequestCoordinator,
         name: nil,
         boot_epoch: "boot-companion",
         store_opts: [transport: "companion"] ++ store_opts,
         recover?: false}
      )

    turns = start_supervised!({TurnsStub, self()})

    grants =
      start_supervised!(
        {GrantsDouble, {test_pid, fn media -> {:ok, "/granted/#{media.ref}.ogg"} end}}
      )

    start_supervised!(
      Supervisor.child_spec({DynamicSupervisor, name: connections, strategy: :one_for_one},
        id: connections
      )
    )

    request_opts = [
      store_opts: store_opts,
      request_coordinator: coordinator,
      gateway: GatewayStub,
      agent_server: queue_owner,
      settlement_owner: turns,
      # The engine's role (`Home.Role`), set here so no test reads the boot's.
      engine_role: %{role: :primary, primary: nil}
    ]

    endpoint_opts = [
      name: :"companion_conn_endpoint_#{unique}",
      socket_path: socket_path,
      max_clients: 2,
      connection_supervisor: connections,
      connection_opts: [
        registry: registry,
        request_opts: request_opts,
        media_grants: grants,
        media_grants_module: GrantsDouble,
        primary_epoch: fn -> {:ok, 2} end
      ]
    ]

    start_supervised!({Endpoint, endpoint_opts})

    %{
      endpoint_opts: endpoint_opts,
      request_opts: request_opts,
      socket_path: socket_path,
      registry: registry,
      store_opts: store_opts,
      coordinator: coordinator,
      queue_owner: queue_owner,
      turns: turns,
      grants: grants
    }
  end

  test "the socket is owner-only", %{socket_path: path} do
    assert {:ok, %File.Stat{mode: mode}} = File.stat(path)
    assert Bitwise.band(mode, 0o777) == 0o600
  end

  # A command Fermix confines gets no answer here (`SocketPeer.admit/2`; the
  # real kernel check runs in `SocketReachTest`): no history, no turn, no card.
  test "a peer the socket does not answer is closed before any connection starts", ctx do
    path =
      Path.join(
        System.tmp_dir!(),
        "fermix-companion-gated-#{System.unique_integer([:positive])}.sock"
      )

    on_exit(fn -> FermixTestSupport.SafeRm.rm(path) end)
    name = :"companion_gated_endpoint_#{System.unique_integer([:positive])}"

    gated =
      Keyword.merge(ctx.endpoint_opts,
        name: name,
        socket_path: path,
        peer_gate: fn _socket -> {:error, {:sandboxed, 4242}} end
      )

    start_supervised!({Endpoint, gated}, id: :gated_endpoint)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        client = connect(path)
        hello = Jason.encode!(%{"type" => "client_hello", "protocol_version" => 7}) <> "\n"
        # The gate closes the connection as soon as it is accepted, so this hello
        # leaves before that close or meets it; the send's answer says which, and
        # the test holds neither. The read below is what shows the peer unanswered.
        _ = :gen_tcp.send(client, hello)
        assert :gen_tcp.recv(client, 0, 2_000) == {:error, :closed}
      end)

    assert log =~ "#{path} refused a connection: process 4242 runs sandboxed"
    assert Endpoint.connection_count(name) == 0
  end

  test "the handshake is mandatory and one-shot", %{socket_path: path} do
    early = connect(path)
    send_line(early, %{"type" => "read_state", "profile_id" => "main", "read_up_to_seq" => 1})
    assert %{"type" => "error", "reason" => "handshake_required"} = recv(early)
    assert closed?(early)

    client = connect(path)
    send_line(client, %{"type" => "client_hello", "protocol_version" => 8})

    assert recv(client) == %{
             "type" => "server_hello",
             "min_version" => 7,
             "max_version" => 10,
             "primary_epoch" => 2,
             "role" => "primary",
             "commands" => CommandRegistry.catalog()
           }

    send_line(client, %{"type" => "client_hello", "protocol_version" => 8})
    assert %{"type" => "error", "reason" => "unexpected_client_hello"} = recv(client)
    assert closed?(client)
  end

  # Version 8 lets a reply carry its events, and version 7 is still served.
  # Each connection is known by the version its hello declared.
  test "a version 7 and a version 8 client are both served, each known by its version", ctx do
    old = hello(ctx.socket_path, 7)
    new = hello(ctx.socket_path, 8)

    versions =
      ctx.registry
      |> Registry.lookup("main")
      |> Enum.map(fn {_connection, version} -> version end)
      |> Enum.sort()

    assert versions == [7, 8]

    for client <- [old, new] do
      send_line(client, %{"type" => "read_state", "profile_id" => "main", "read_up_to_seq" => 0})
      assert %{"type" => "read_state"} = recv(client)
    end
  end

  # Every client now reads `row_updated` (version 3), a proposal's end
  # (version 4), a follow-up's card (version 5), a step's reasoning and a
  # tool's start with its words (version 6) and a file's answer (version 7).
  # What version 8 brought, a reply's `events` block, never reaches the
  # version 7 client: its `text_done` and its `row` leave without it
  # (`ReplyBlocks.for_session/5`), and the version 8 client's carry it.
  test "every event reaches both clients; a reply's events reach the version 8 client only",
       ctx do
    old = hello(ctx.socket_path, 7)
    new = hello(ctx.socket_path, 8)

    :ok = Companion.broadcast("main", Output.turn_done("turn-quiet"), ctx.registry)
    :ok = Companion.broadcast("main", Output.row_updated("main", 21), ctx.registry)

    resolved = %{
      "t" => "proposal_resolved",
      "profile_id" => "main",
      "proposal_id" => "cpr_1",
      "state" => "expired",
      "sentence" => "That proposal expired; nothing ran."
    }

    :ok = Companion.broadcast("main", resolved, ctx.registry)
    :ok = Companion.broadcast("main", follow_up_card(), ctx.registry)
    :ok = Companion.broadcast("main", Output.reasoning("turn-next", "**Reading**"), ctx.registry)

    start = Output.tool_start("turn-next", "web_search", "Searching the web")
    :ok = Companion.broadcast("main", start, ctx.registry)

    places = %{"type" => "places", "places" => [place()]}
    events = %{"type" => "events", "events" => [event_card()]}

    done = %{
      "t" => "text_done",
      "turn_id" => "turn-next",
      "server_seq" => 3,
      "text" => "Hi",
      "blocks" => [places, events]
    }

    :ok = Companion.broadcast("main", done, ctx.registry)

    for client <- [new, old] do
      assert recv(client) == %{"type" => "turn_done", "turn_id" => "turn-quiet"}

      assert recv(client) == %{
               "type" => "row_updated",
               "profile_id" => "main",
               "server_seq" => 21
             }
    end

    for client <- [new, old] do
      assert %{"type" => "proposal_resolved", "proposal_id" => "cpr_1"} = recv(client)
    end

    for client <- [new, old] do
      assert %{"type" => "proposal", "proposal" => %{"proposal_id" => "cft_1"}} = recv(client)

      assert recv(client) == %{
               "type" => "reasoning",
               "turn_id" => "turn-next",
               "text" => "**Reading**"
             }
    end

    for client <- [new, old] do
      assert %{"type" => "tool_event", "activity" => "Searching the web"} = recv(client)
    end

    assert %{"type" => "text_done", "blocks" => [^places, ^events]} = recv(new)
    assert %{"type" => "text_done", "blocks" => [^places]} = recv(old)

    row = %{
      "t" => "row",
      "profile_id" => "main",
      "server_seq" => 4,
      "role" => "assistant",
      "text" => "Only events.",
      "ts" => "2026-11-12T15:05:12Z",
      "media_refs" => [],
      "blocks" => [events]
    }

    :ok = Companion.broadcast("main", row, ctx.registry)
    assert %{"type" => "row", "blocks" => [^events]} = recv(new)
    assert %{"type" => "row", "server_seq" => 4} = old_row = recv(old)
    refute Map.has_key?(old_row, "blocks")

    status = %{"t" => "attach_status", "attach_id" => "mac-att-1", "status" => "present"}
    :ok = Companion.broadcast("main", status, ctx.registry)

    for client <- [new, old],
        do: assert(%{"type" => "attach_status", "attach_id" => "mac-att-1"} = recv(client))

    assert_nothing_before_read_state([old, new])
  end

  # Version 8: the block types sent by name (`choices`, `email_drafts`) reach
  # a connection only when its hello named them (`client_hello.draws`), and a
  # row with drafts reaches it with its text cut to the reply's sentence;
  # every other connection, one that named none and one on version 7, is
  # sent the whole text and neither block.
  test "a connection is sent the block types its hello named, from version 8", ctx do
    restart_endpoint_for(ctx, 4)
    named = hello(ctx.socket_path, 8, %{"draws" => ["choices", "email_drafts", "maps"]})
    choices_only = hello(ctx.socket_path, 8, %{"draws" => ["choices"]})
    plain = hello(ctx.socket_path, 8)
    old = hello(ctx.socket_path, 7, %{"draws" => ["choices", "email_drafts"]})

    sentence = "Drafted. Send it from your Gmail?"
    drafts = %{"type" => "email_drafts", "drafts" => [draft()]}
    choices = %{"type" => "choices", "choices" => ["Send it", "Not now"]}
    stored = ReplyBlocks.stored_text(sentence, drafts["drafts"])

    done = %{
      "t" => "text_done",
      "turn_id" => "turn-drafts",
      "server_seq" => 5,
      "text" => stored,
      "blocks" => [drafts, choices]
    }

    :ok = Companion.broadcast("main", done, ctx.registry)

    assert %{"text" => ^sentence, "blocks" => [^drafts, ^choices]} = recv(named)
    assert %{"text" => ^stored, "blocks" => [^choices]} = recv(choices_only)

    for client <- [plain, old] do
      assert %{"type" => "text_done", "text" => ^stored} = line = recv(client)
      refute Map.has_key?(line, "blocks")
    end

    assert_nothing_before_read_state([named, choices_only, plain, old])
  end

  # A turn a connection carries says it draws each type its hello named, from
  # version 8, read off the connection (`ReplyBlocks.drawn_types/4`), as its
  # lists and its events are.
  test "a turn says it draws the types its connection's hello named, from version 8", ctx do
    restart_endpoint_for(ctx, 4)

    clients = [
      {hello(ctx.socket_path, 8, %{"draws" => ["choices", "email_drafts"]}), "named-1"},
      {hello(ctx.socket_path, 8, %{"draws" => ["email_drafts"]}), "drafts-1"},
      {hello(ctx.socket_path, 8), "plain-1"},
      {hello(ctx.socket_path, 7, %{"draws" => ["choices", "email_drafts"]}), "old-1"}
    ]

    for {client, id} <- clients do
      send_line(client, message(id, "hi"))
      accepted!(client, id)
    end

    stamps =
      for _client <- clients do
        assert_receive {:gateway_ingest, message, _opts}, @arrival_ms
        {message.id, message.metadata[:draws_choices], message.metadata[:draws_email_drafts]}
      end

    assert Enum.sort(stamps) == [
             {"drafts-1", nil, true},
             {"named-1", true, true},
             {"old-1", nil, nil},
             {"plain-1", nil, nil}
           ]
  end

  # The codec reads `draws` by the phone's rule: a hello whose `draws` is not
  # a list is refused, and the connection closed.
  test "a hello whose draws is not a list is refused invalid_field and closed", ctx do
    client = connect(ctx.socket_path)
    send_line(client, %{"type" => "client_hello", "protocol_version" => 8, "draws" => "choices"})

    assert recv(client) == %{"type" => "error", "reason" => "invalid_field", "field" => "draws"}
    assert closed?(client)
  end

  # Companion protocol 6 (M75 lean v1 §7): the app reads `home.status` when
  # Always On changed, never on a timer. A connection in the window, version
  # 7 or 8, is told once after its hello unless Always On is off, and again at
  # every change.
  describe "Always On (version 6)" do
    test "a version 7 and a version 8 client are told after their hello and at a change", ctx do
      {watch, read} = start_watch!(%{key: :ready, off: false, next_change_ms: nil})
      restart_endpoint(ctx, status_watch: watch)

      six = hello(ctx.socket_path, 7)
      seven = hello(ctx.socket_path, 8)
      settle_watch(watch)

      for client <- [six, seven], do: assert(recv(client) == %{"type" => "home_status_changed"})
      assert_nothing_before_read_state([six, seven])

      Agent.update(read, &%{&1 | key: :moving})
      :ok = StatusWatch.changed(watch, :move)
      settle_watch(watch)

      for client <- [six, seven], do: assert(recv(client) == %{"type" => "home_status_changed"})
      assert_nothing_before_read_state([six, seven])
    end

    test "a version 7 client is told nothing at its hello while Always On is off", ctx do
      {watch, read} = start_watch!(%{key: :off, off: true, next_change_ms: nil})
      restart_endpoint(ctx, status_watch: watch)

      six = hello(ctx.socket_path, 7)
      settle_watch(watch)
      assert_nothing_before_read_state([six])

      # Setting it up is a change, told as any other.
      Agent.update(read, &%{&1 | key: :choose, off: false})
      :ok = StatusWatch.changed(watch, :move)
      settle_watch(watch)
      assert recv(six) == %{"type" => "home_status_changed"}
    end

    test "an unchanged read tells nobody", ctx do
      {watch, _read} = start_watch!(%{key: :on, off: false, next_change_ms: nil})
      restart_endpoint(ctx, status_watch: watch)

      six = hello(ctx.socket_path, 7)
      settle_watch(watch)
      assert recv(six) == %{"type" => "home_status_changed"}

      :ok = StatusWatch.changed(watch, :snapshots)
      settle_watch(watch)
      assert_nothing_before_read_state([six])
    end
  end

  test "a version 6 client is refused as too old", %{socket_path: path} do
    client = connect(path)
    send_line(client, %{"type" => "client_hello", "protocol_version" => 6})

    assert recv(client) == %{
             "type" => "error",
             "reason" => "unsupported_protocol_version",
             "direction" => "client_too_old",
             "client_version" => 6,
             "min_version" => 7,
             "max_version" => 10
           }

    assert closed?(client)
  end

  # FEAT-2: a client that was not connected when an approval went out gets it
  # right after its server_hello, with the time it has left.
  test "an approval still waiting follows the server_hello", ctx do
    {:ok, clock} = Agent.start_link(fn -> 1_000_000 end)

    approvals =
      start_supervised!(
        {Approvals,
         name: nil,
         clock: fn -> Agent.get(clock, & &1) end,
         schedule: fn _message, _delay -> make_ref() end,
         announce: fn _profile, _card, _transport -> :ok end},
        id: :waiting_approvals
      )

    card = Output.approval(%{kind: :soul, text: "Apply?", token: "SOUL-T"})

    assert :ok = Approvals.announce(approvals, "main", card, :companion)
    Agent.update(clock, &(&1 + 120_000))
    restart_endpoint(ctx, approvals: approvals)

    client = connect(ctx.socket_path)
    send_line(client, %{"type" => "client_hello", "protocol_version" => 7})
    assert %{"type" => "server_hello"} = recv(client)

    assert %{"type" => "approval", "approval_id" => id, "ttl_s" => ttl} = recv(client)
    assert id == card["approval_id"]
    assert ttl == 180
  end

  # M106 §8, D12 (stage S6): a heal's proposal waiting in the app is read
  # again from its record after every server_hello, an engine restart
  # included, with the time it has left; a source that cannot answer leaves
  # the hello and the cards in memory as they are.
  test "a heal's card waiting in the app follows the server_hello, read from its record", ctx do
    heal = %{
      "t" => "approval",
      "approval_id" => Output.approval_id(:job_change, "jhl_0a1b2c3d4e5f6a7b"),
      "kind" => "job_change",
      "text" => ~s(Change job "Harbour tide table"?),
      "detail" => "Details: each change in full",
      "token" => "jhl_0a1b2c3d4e5f6a7b",
      "ttl_s" => 86_400,
      "approve_command" => "/confirm jhl_0a1b2c3d4e5f6a7b",
      "deny_command" => "/deny jhl_0a1b2c3d4e5f6a7b"
    }

    approvals = durable_store(:heal_card_approvals, fn "main" -> {:ok, [heal]} end)
    restart_endpoint(ctx, approvals: approvals)

    client = hello(ctx.socket_path)
    assert recv(client) == Map.put(Map.delete(heal, "t"), "type", "approval")
  end

  test "a source of heal cards that cannot answer leaves the hello and the cards in memory",
       ctx do
    approvals = durable_store(:failing_approvals, fn "main" -> {:error, :repo_timeout} end)
    card = Output.approval(%{kind: :soul, text: "Apply?", token: "SOUL-T"})
    assert :ok = Approvals.announce(approvals, "main", card, :companion)
    restart_endpoint(ctx, approvals: approvals)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        client = hello(ctx.socket_path)
        assert %{"type" => "approval", "token" => "SOUL-T"} = recv(client)
      end)

    assert log =~ "the waiting cards could not be read from their records"
  end

  # R1-2: a card raised on the phone resolves only from the phone (M19 §9.5),
  # so the Mac is never re-sent it, and what a Mac request resolves is told
  # to the Mac alone.
  test "the Mac is re-sent only its own waiting approvals, and hears only its resolutions",
       ctx do
    test_pid = self()

    approvals =
      start_supervised!(
        {Approvals,
         name: nil,
         schedule: fn _message, _delay -> make_ref() end,
         announce: fn profile, event, audience ->
           send(test_pid, {:announced, profile, event, audience})
           :ok
         end},
        id: :origin_approvals
      )

    phone_card = Output.approval(%{kind: :sandbox, text: "Phone?", token: "PHONE-T"})
    mac_card = Output.approval(%{kind: :sandbox, text: "Mac?", token: "MAC-T"})
    assert :ok = Approvals.announce(approvals, "main", phone_card, :mobile)
    assert :ok = Approvals.announce(approvals, "main", mac_card, :companion)

    stop_supervised!(Endpoint)

    ctx.endpoint_opts
    |> Keyword.put(:connection_opts,
      registry: ctx.registry,
      approvals: approvals,
      request_opts: ctx.request_opts ++ [approvals: approvals]
    )
    |> then(&start_supervised!({Endpoint, &1}))

    client = hello(ctx.socket_path)
    assert %{"type" => "approval", "token" => "MAC-T"} = recv(client)

    send_line(client, message("mac-approve", "/confirm MAC-T"))
    assert %{"type" => "accepted", "client_msg_id" => "mac-approve"} = recv(client)
    assert_receive {:gateway_ingest, _message, gateway_opts}, 2_000

    resolve = gateway_opts[:approval_resolution_fn]
    assert :ok = resolve.(%{kind: :sandbox, token: "MAC-T", outcome: :approved})

    assert_receive {:announced, "main", %{"t" => "approval_resolved", "outcome" => "approved"},
                    :companion}

    assert [%{"token" => "PHONE-T"}] = Approvals.pending(approvals, "main", :mobile)
    assert Approvals.pending(approvals, "main", :companion) == []
  end

  test "a client outside the window learns which side must update", %{socket_path: path} do
    client = connect(path)
    send_line(client, %{"type" => "client_hello", "protocol_version" => 11})

    assert recv(client) == %{
             "type" => "error",
             "reason" => "unsupported_protocol_version",
             "direction" => "client_too_new",
             "client_version" => 11,
             "min_version" => 7,
             "max_version" => 10
           }

    assert closed?(client)
  end

  # M97 §3.4: the window runs both ways. A newer client that still speaks
  # this daemon's newest is served it, and the hello names it; one that does
  # not, or does not say, is refused as before; one inside the window is
  # served its own, and the hello names nothing more.
  test "a newer client is served the daemon's newest where it still speaks it",
       %{socket_path: path} do
    served = connect(path)

    send_line(served, %{
      "type" => "client_hello",
      "protocol_version" => 11,
      "min_protocol_version" => 10
    })

    assert %{"type" => "server_hello", "protocol_version" => 10, "max_version" => 10} =
             recv(served)

    own = connect(path)

    send_line(own, %{
      "type" => "client_hello",
      "protocol_version" => 8,
      "min_protocol_version" => 7
    })

    assert %{"type" => "server_hello"} = hello = recv(own)
    refute Map.has_key?(hello, "protocol_version")
  end

  test "a newer client that does not still speak the daemon's newest is refused as before",
       %{socket_path: path} do
    for min <- [11, nil] do
      refused = connect(path)
      line = %{"type" => "client_hello", "protocol_version" => 11}
      send_line(refused, if(min, do: Map.put(line, "min_protocol_version", min), else: line))

      assert %{
               "type" => "error",
               "reason" => "unsupported_protocol_version",
               "direction" => "client_too_new",
               "client_version" => 11
             } = recv(refused)

      assert closed?(refused)
    end
  end

  test "a message is claimed once, acknowledged, and a resend never runs twice", ctx do
    client = hello(ctx.socket_path)
    watcher = hello(ctx.socket_path)
    msg = message("mac-1", "hello from the Mac")

    send_line(client, msg)

    assert %{"type" => "accepted", "client_msg_id" => "mac-1", "duplicate" => false} =
             recv(client)

    # The user's row is announced as it is written, to the sender and to every
    # other connection, whatever becomes of its turn.
    for socket <- [client, watcher] do
      assert %{
               "type" => "row",
               "profile_id" => "main",
               "server_seq" => 1,
               "role" => "user",
               "text" => "hello from the Mac",
               "client_msg_id" => "mac-1",
               "ts" => "20" <> _rest
             } = recv(socket)
    end

    assert_receive {:gateway_ingest, message, gateway_opts}, 2_000

    assert message.channel == "companion"
    assert message.chat_id == "main"
    assert message.content == "hello from the Mac"
    assert message.metadata.companion_attempt == 1
    assert gateway_opts[:channel] == Companion
    assert gateway_opts[:ingress_context] == %{transport: :companion}

    send_line(client, msg)
    assert %{"type" => "accepted", "client_msg_id" => "mac-1", "duplicate" => true} = recv(client)
    refute_receive {:gateway_ingest, _message, _opts}, 200
    assert {:error, :timeout} = :gen_tcp.recv(watcher, 0, 200)

    assert {:ok, %{status: "running", transport: "companion", authenticated_device_id: nil}} =
             Timeline.get_client_request("main", "mac-1", ctx.store_opts)
  end

  test "a message counts once as an inbound companion message, and its resend not again",
       ctx do
    test_pid = self()
    handler = "companion-inbound-#{System.unique_integer([:positive])}"
    connections = ctx.endpoint_opts[:connection_supervisor]

    # The events carry no id of this test, and other async tests run companion
    # connections too: forward only what one of this test's own connections
    # (or a worker it started) emitted.
    :ok =
      :telemetry.attach_many(
        handler,
        [[:fermix, :channel, :parse], [:fermix, :channel, :message]],
        fn event, measurements, metadata, _config ->
          if metadata.channel == :companion and own_connection?(connections),
            do: send(test_pid, {event, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    client = hello(ctx.socket_path)
    msg = message("mac-count", "count me once")

    send_line(client, msg)
    assert %{"type" => "accepted", "duplicate" => false} = recv(client)
    assert %{"type" => "row", "client_msg_id" => "mac-count"} = recv(client)

    assert_receive {[:fermix, :channel, :parse], %{duration_us: _parse_us}, %{status: :ok}},
                   2_000

    assert_receive {[:fermix, :channel, :message], %{count: 1, duration_us: us},
                    %{direction: :inbound}}

    assert is_integer(us) and us >= 0

    send_line(client, msg)
    assert %{"type" => "accepted", "duplicate" => true} = recv(client)
    refute_receive {[:fermix, :channel, :message], _measurements, %{direction: :inbound}}, 200
  end

  test "a reused id with other content is a conflict and the connection stays", ctx do
    client = hello(ctx.socket_path)
    send_line(client, message("mac-2", "first"))
    assert %{"type" => "accepted"} = recv(client)
    assert %{"type" => "row", "client_msg_id" => "mac-2"} = recv(client)
    assert_receive {:gateway_ingest, _message, _opts}, 2_000

    send_line(client, message("mac-2", "different"))

    assert %{
             "type" => "error",
             "reason" => "client_message_conflict",
             "client_msg_id" => "mac-2"
           } = recv(client)

    send_line(client, %{
      "type" => "history_pull",
      "profile_id" => "main",
      "after_seq" => 0,
      "limit" => 10
    })

    assert %{"type" => "history_page"} = recv(client)
  end

  test "history pages forward and backward over the shared timeline", ctx do
    Enum.each(1..3, fn index ->
      assert {:ok, _row} =
               Timeline.append(
                 "main",
                 %{role: "assistant", content: "row #{index}"},
                 ctx.store_opts
               )
    end)

    client = hello(ctx.socket_path)

    send_line(client, %{
      "type" => "history_pull",
      "profile_id" => "main",
      "after_seq" => 0,
      "limit" => 2
    })

    assert %{
             "type" => "history_page",
             "messages" => [
               %{"server_seq" => 1, "ts" => _ts, "media_refs" => []},
               %{"server_seq" => 2}
             ],
             "next_after_seq" => 2,
             "history_head_seq" => 3
           } = recv(client)

    send_line(client, %{
      "type" => "history_pull",
      "profile_id" => "main",
      "before_seq" => 3,
      "limit" => 1
    })

    page = recv(client)
    assert [%{"server_seq" => 2, "content" => "row 2"}] = page["messages"]
    assert page["next_before_seq"] == 2
    refute Map.has_key?(page, "next_after_seq")
  end

  test "a row announced while its page is read reaches the socket after the page", ctx do
    unique = System.unique_integer([:positive])
    socket_path = Path.join(System.tmp_dir!(), "fermix-companion-page-#{unique}.sock")
    connections = :"companion_page_sup_#{unique}"
    on_exit(fn -> FermixTestSupport.SafeRm.rm(socket_path) end)

    start_supervised!(
      Supervisor.child_spec({DynamicSupervisor, name: connections, strategy: :one_for_one},
        id: connections
      )
    )

    request_opts = [
      store: AnnouncingStore,
      store_opts: [announce_registry: ctx.registry] ++ ctx.store_opts
    ]

    start_supervised!(
      {Endpoint,
       name: :"companion_page_endpoint_#{unique}",
       socket_path: socket_path,
       max_clients: 1,
       connection_supervisor: connections,
       connection_opts: [registry: ctx.registry, request_opts: request_opts]},
      id: :page_endpoint
    )

    client = hello(socket_path)

    send_line(client, %{
      "type" => "history_pull",
      "profile_id" => "main",
      "after_seq" => 0,
      "limit" => 5
    })

    assert %{"type" => "history_page", "messages" => []} = recv(client)
    assert %{"type" => "text_done", "server_seq" => 99} = recv(client)
  end

  # The history a page carries leaves by the same filter as a live row: a
  # reply stored with an events block reaches a version 7 client without it.
  test "a history page carries a reply's events to a version 8 client only", ctx do
    places = %{"type" => "places", "places" => [place()]}
    events = %{"type" => "events", "events" => [event_card()]}

    assert {:ok, _row} =
             Timeline.append(
               "main",
               %{role: "assistant", content: "Done.", kind: "text", blocks: [places, events]},
               ctx.store_opts
             )

    assert {:ok, _row} =
             Timeline.append(
               "main",
               %{role: "assistant", content: "Moved.", kind: "text", blocks: [events]},
               ctx.store_opts
             )

    pull = %{"type" => "history_pull", "profile_id" => "main", "after_seq" => 0, "limit" => 5}

    old = hello(ctx.socket_path, 7)
    send_line(old, pull)
    assert %{"type" => "history_page", "messages" => [first, second]} = recv(old)
    assert first["blocks"] == [places]
    refute Map.has_key?(second, "blocks")

    new = hello(ctx.socket_path, 8)
    send_line(new, pull)
    assert %{"type" => "history_page", "messages" => [first, second]} = recv(new)
    assert first["blocks"] == [places, events]
    assert second["blocks"] == [events]
  end

  test "search answers hits with plain excerpts and their matched ranges", ctx do
    assert {:ok, _row} =
             Timeline.append("main", %{role: "user", content: "book the dentist"}, ctx.store_opts)

    client = hello(ctx.socket_path)

    send_line(client, %{
      "type" => "history_search",
      "profile_id" => "main",
      "query" => "dent",
      "limit" => 5
    })

    assert %{
             "type" => "search_results",
             "profile_id" => "main",
             "query" => "dent",
             "hits" => [
               %{
                 "server_seq" => 1,
                 "role" => "user",
                 "excerpt" => "book the dentist",
                 "ranges" => [%{"start" => 9, "length" => 7}]
               }
             ]
           } = recv(client)
  end

  test "read state is told to every connection watching the profile", ctx do
    append_rows(ctx, 5)
    first = hello(ctx.socket_path)
    second = hello(ctx.socket_path)

    send_line(first, %{"type" => "read_state", "profile_id" => "main", "read_up_to_seq" => 4})

    assert %{"type" => "read_state", "read_up_to_seq" => 4} = recv(first)
    assert %{"type" => "read_state", "read_up_to_seq" => 4} = recv(second)

    # A frontier is never ahead of the timeline.
    send_line(first, %{"type" => "read_state", "profile_id" => "main", "read_up_to_seq" => 99})
    assert %{"type" => "read_state", "read_up_to_seq" => 5} = recv(first)
  end

  # The wire allows any u64 cursor and SQLite holds i64: every cursor past the
  # timeline answers, and the Repo that serves all of core stays up.
  test "cursors beyond SQLite's range answer on the companion socket", ctx do
    append_rows(ctx, 2)
    repo_pid = Process.whereis(ctx.store_opts[:repo])
    client = hello(ctx.socket_path)

    for cursor <- [
          9_223_372_036_854_775_807,
          9_223_372_036_854_775_808,
          18_446_744_073_709_551_615
        ] do
      send_line(client, %{
        "type" => "history_pull",
        "profile_id" => "main",
        "after_seq" => cursor,
        "limit" => 5
      })

      assert %{"type" => "history_page", "messages" => [], "next_after_seq" => ^cursor} =
               recv(client)

      send_line(client, %{
        "type" => "history_pull",
        "profile_id" => "main",
        "before_seq" => cursor,
        "limit" => 5
      })

      assert %{"type" => "history_page", "messages" => [_first, _second]} = recv(client)

      send_line(client, %{
        "type" => "history_search",
        "profile_id" => "main",
        "query" => "row",
        "before_seq" => cursor,
        "limit" => 5
      })

      assert %{"type" => "search_results", "hits" => [_ | _]} = recv(client)

      send_line(client, %{
        "type" => "read_state",
        "profile_id" => "main",
        "read_up_to_seq" => cursor
      })

      assert %{"type" => "read_state", "read_up_to_seq" => 2} = recv(client)
    end

    assert Process.whereis(ctx.store_opts[:repo]) == repo_pid
  end

  # One page is one line the Mac reads under a 64 KiB cap: rows are cut at the
  # byte budget, newest kept going back, oldest kept going forward.
  test "a history page is cut to fit one line", ctx do
    long = String.duplicate("z", 25 * 1_024)

    for _row <- 1..4 do
      assert {:ok, _row} =
               Timeline.append("main", %{role: "assistant", content: long}, ctx.store_opts)
    end

    client = hello(ctx.socket_path)

    send_line(client, %{
      "type" => "history_pull",
      "profile_id" => "main",
      "after_seq" => 0,
      "limit" => 10
    })

    forward = recv(client)
    assert Enum.map(forward["messages"], & &1["server_seq"]) == [1, 2]
    assert forward["next_after_seq"] == 2

    send_line(client, %{
      "type" => "history_pull",
      "profile_id" => "main",
      "before_seq" => 5,
      "limit" => 10
    })

    backward = recv(client)
    assert Enum.map(backward["messages"], & &1["server_seq"]) == [3, 4]
    assert backward["next_before_seq"] == 3
  end

  # A request the gateway answered without a turn (here a slash command typed
  # as text) is complete once ingest returns, instead of left running and run
  # again at every boot.
  test "a request answered without a turn is completed at once", ctx do
    client = hello(ctx.socket_path)
    send_line(client, message("inline-1", "/status"))
    assert %{"type" => "accepted", "client_msg_id" => "inline-1"} = recv(client)
    assert %{"type" => "row", "client_msg_id" => "inline-1"} = recv(client)
    assert_receive {:gateway_ingest, _message, _opts}, 2_000

    # The settlement owner reports once it has settled the request.
    assert_receive {:settled_inline, "inline-1", :ok}, 2_000

    assert {:ok, %{status: "completed"}} =
             Timeline.get_client_request("main", "inline-1", ctx.store_opts)
  end

  # R4-2: a request that fails after its worker returned (an inline settlement
  # the settlement owner could not record) is told through this socket's own
  # error builder, as a failed worker is; at boot recovery nobody is waiting.
  test "a request's late failure is told in this socket's own error", ctx do
    client = hello(ctx.socket_path)
    [{connection, 7}] = Registry.lookup(ctx.registry, "main")

    assert :ok = Connection.transport(connection).report_failure.("mac-late", {:exit, :timeout})

    assert recv(client) == %{
             "type" => "error",
             "reason" => "request_failed",
             "message" => "{:exit, :timeout}",
             "client_msg_id" => "mac-late"
           }

    assert :ok = Connection.transport(nil).report_failure.("mac-recovered", :already_settled)
  end

  test "turn events reach the socket, and each stream snapshot is sent as its unsent suffix",
       ctx do
    client = hello(ctx.socket_path)
    [{connection, 7}] = Registry.lookup(ctx.registry, "main")

    send(connection, {:companion_stream, "turn-1", {:snapshot, "Hel"}})
    send(connection, {:companion_stream, "turn-1", {:snapshot, "Hello"}})
    send(connection, {:companion_stream, "turn-1", :reset})
    send(connection, {:companion_stream, "turn-1", {:snapshot, "Next"}})

    assert %{"type" => "text_delta", "turn_id" => "turn-1", "text" => "Hel"} = recv(client)
    assert %{"type" => "text_delta", "text" => "lo"} = recv(client)
    assert %{"type" => "text_delta", "text" => "Next"} = recv(client)

    send(
      connection,
      {:companion_event,
       %{"t" => "text_done", "turn_id" => "turn-1", "server_seq" => 9, "text" => "Hello Next"}}
    )

    assert %{"type" => "text_done", "server_seq" => 9} = recv(client)
  end

  test "cancel records itself on the named request before stopping its turn, and answers nothing",
       ctx do
    client = hello(ctx.socket_path)
    send_line(client, message("mac-7", "a long answer, please"))
    assert %{"type" => "accepted", "duplicate" => false} = recv(client)
    assert %{"type" => "row", "client_msg_id" => "mac-7"} = recv(client)
    assert_receive {:gateway_ingest, _message, _opts}, 2_000

    send_line(client, %{"type" => "cancel", "profile_id" => "main", "client_msg_id" => "mac-7"})
    assert_receive {:turns_cancel, "main", "mac-7"}, 2_000
    assert {:error, :timeout} = :gen_tcp.recv(client, 0, 200)

    assert {:ok, %{status: "running", cancelled_at: %DateTime{}}} =
             Timeline.get_client_request("main", "mac-7", ctx.store_opts)

    # A request that already settled, or one never claimed, is left alone.
    assert {:ok, _request} =
             Timeline.complete_client_request("main", "mac-7", 1, %{}, ctx.store_opts)

    send_line(client, %{"type" => "cancel", "profile_id" => "main", "client_msg_id" => "mac-7"})
    send_line(client, %{"type" => "cancel", "profile_id" => "main", "client_msg_id" => "mac-8"})
    refute_receive {:turns_cancel, _profile, _id}, 200
    assert {:error, :timeout} = :gen_tcp.recv(client, 0, 200)

    send_line(client, %{"type" => "cancel", "profile_id" => "work", "client_msg_id" => "mac-7"})
    assert %{"type" => "error", "reason" => "unsupported_profile"} = recv(client)
  end

  # M56 §4.6: a version 2 cancel naming a GPT-Live task that outlived its
  # call; one not running under exactly those ids is refused with a sentence,
  # and the connection stays open.
  test "a cancel naming a task that is not running is refused and the connection kept", ctx do
    client = hello(ctx.socket_path, 7)

    task_ref = %{
      "call_uuid" => "3f2b8c1e-5a4d-4e6f-9b8a-7c6d5e4f3a2b",
      "task_id" => "dg_1",
      "revision" => 1
    }

    send_line(client, %{
      "type" => "cancel",
      "profile_id" => "main",
      "client_msg_id" => "mac-9",
      "task_ref" => task_ref
    })

    assert recv(client) == %{
             "type" => "error",
             "reason" => "request_failed",
             "message" => "No task of that call is still running under that revision."
           }

    refute_received {:turns_cancel, _profile, _id}

    send_line(client, %{"type" => "read_state", "profile_id" => "main", "read_up_to_seq" => 0})
    assert %{"type" => "read_state"} = recv(client)
  end

  test "protocol violations are answered once and close the connection", ctx do
    oversized = hello(ctx.socket_path)
    :ok = :gen_tcp.send(oversized, String.duplicate("x", 65_537))
    assert %{"type" => "error", "reason" => "line_too_large"} = recv(oversized)
    assert closed?(oversized)

    unknown = hello(ctx.socket_path)
    send_line(unknown, %{"type" => "ping"})
    assert %{"type" => "error", "reason" => "unknown_event", "event" => "ping"} = recv(unknown)
    assert closed?(unknown)
  end

  test "a client over the cap is told so and closed", ctx do
    _first = hello(ctx.socket_path)
    _second = hello(ctx.socket_path)
    third = connect(ctx.socket_path)
    assert %{"type" => "error", "reason" => "max_clients_reached"} = recv(third)
    assert closed?(third)
  end

  # M75: a request an earlier boot left running may have run before the
  # restart, so recovery settles it uncertain and never runs it again; its
  # turn ends for every Mac connection with the word that says so. A home
  # with no primary epoch yet is the same engine.
  test "boot recovery settles a request an earlier boot left running, never runs it", ctx do
    store_opts = [transport: "companion"] ++ ctx.store_opts
    claim_held(store_opts, "mac-restart-9", "boot-earlier")

    assert {:ok, {:started, _request}} =
             Timeline.start_client_request("main", "mac-restart-9", "boot-earlier", store_opts)

    # Boot recovery speaks to the connections of the daemon's own registry.
    {:ok, _owner} = Registry.register(Companion.registry(), "main", 4)
    start_recovering_coordinator(ctx, store_opts, "boot-later")

    assert_receive {:companion_event,
                    %{
                      "t" => "turn_error",
                      "turn_id" => "turn-mac-restart-9",
                      "code" => "uncertain_after_restart"
                    }},
                   @arrival_ms

    refute_receive {:gateway_ingest, _message, _opts}, 200

    assert {:ok, %{status: "uncertain", attempt: 1, runner_epoch: "boot-earlier"}} =
             Timeline.get_client_request("main", "mac-restart-9", ctx.store_opts)
  end

  # A request an earlier boot of this engine accepted but never started has had
  # no effect, so it runs.
  test "boot recovery runs a request an earlier boot accepted and never started", ctx do
    store_opts = [transport: "companion"] ++ ctx.store_opts
    claim_held(store_opts, "mac-waiting-9", "boot-earlier")
    start_recovering_coordinator(ctx, store_opts, "boot-later")

    assert_receive {:gateway_ingest, message, _opts}, @arrival_ms
    assert message.metadata.client_msg_id == "mac-waiting-9"
    assert message.metadata.companion_attempt == 1

    assert {:ok, %{status: "running", runner_epoch: "boot-later"}} =
             Timeline.get_client_request("main", "mac-waiting-9", ctx.store_opts)
  end

  # M75: a device-role engine runs the retired copy of a moved home. Its
  # recovery runs nothing and writes nothing into that timeline, and announces
  # nothing: the request is the new primary's to settle.
  test "a device-role boot recovers nothing: no row written, no event, no turn", ctx do
    test_pid = self()
    store_opts = [transport: "companion"] ++ ctx.store_opts
    claim_held(store_opts, "mac-retired-9", "boot-earlier")
    {:ok, _owner} = Registry.register(Companion.registry(), "main", 4)

    coordinator =
      start_recovering_coordinator(ctx, store_opts, "boot-device",
        engine_role: %{role: :device, primary: "vm.example.test"},
        recovery_launcher: fn task ->
          send(test_pid, :recovery_launched)
          {:ok, spawn(task)}
        end
      )

    # Recovery is decided in `handle_continue`, before this call is served.
    assert is_binary(RequestCoordinator.epoch(coordinator))
    refute_received :recovery_launched
    refute_received {:gateway_ingest, _message, _opts}
    refute_received {:companion_event, %{"t" => "turn_error"}}

    assert {:ok, %{status: "accepted", attempt: 0, runner_epoch: "boot-earlier"}} =
             Timeline.get_client_request("main", "mac-retired-9", ctx.store_opts)

    assert {:ok, %{messages: []}} = Timeline.history_page("main", ctx.store_opts)
  end

  # M75: a device-role engine runs a retired copy of a moved home, and opens no
  # database. A read receipt or a cancel from the app would write that copy, and
  # a page of history, a search or the lists would read it, so each is refused
  # by name, and nothing is read or written.
  test "a device-role engine refuses the store's reads and writes by name", ctx do
    store_opts = [transport: "companion"] ++ ctx.store_opts
    claim_held(store_opts, "mac-retired-1", "boot-earlier")
    assert {:ok, _row} = Timeline.append("main", %{role: "user", content: "kept"}, ctx.store_opts)
    assert {:ok, frontier} = Timeline.read_frontier("main", ctx.store_opts)
    restart_in_role(ctx, %{role: :device, primary: "vm.example.test"})
    client = hello(ctx.socket_path)

    refusal = %{
      "type" => "error",
      "reason" => "request_failed",
      "message" => "This engine runs in the device role; the primary is vm.example.test."
    }

    send_line(client, %{"type" => "read_state", "profile_id" => "main", "read_up_to_seq" => 1})
    assert recv(client) == refusal

    cancel = %{"type" => "cancel", "profile_id" => "main", "client_msg_id" => "mac-retired-1"}
    send_line(client, cancel)
    assert recv(client) == refusal

    pull = %{"type" => "history_pull", "profile_id" => "main", "after_seq" => 0, "limit" => 10}
    send_line(client, pull)
    assert recv(client) == refusal

    search = %{
      "type" => "history_search",
      "profile_id" => "main",
      "query" => "kept",
      "limit" => 5
    }

    send_line(client, search)
    assert recv(client) == refusal

    lists = hello(ctx.socket_path, 7)
    send_line(lists, %{"type" => "checklists_pull", "profile_id" => "main"})
    assert recv(lists) == refusal
    list_id = "ck_0a1b2c3d4e"
    send_line(lists, %{"type" => "checklist_pull", "profile_id" => "main", "list_id" => list_id})
    assert recv(lists) == refusal

    refute_received {:turns_cancel, _profile, _id}
    assert {:ok, ^frontier} = Timeline.read_frontier("main", ctx.store_opts)

    assert {:ok, %{status: "accepted", cancelled_at: nil}} =
             Timeline.get_client_request("main", "mac-retired-1", ctx.store_opts)
  end

  # M75: while this home moves, a device-role engine holds the message the way
  # a desktop does while its server is unreachable: the app keeps it and sends
  # it again once the move ends and the engine is back.
  test "while the home moves, a message is refused as primary_unreachable, kept", ctx do
    restart_in_role(ctx, %{role: :device, primary: nil},
      move_in_progress: fn -> {:ok, "north-box"} end
    )

    client = hello(ctx.socket_path)
    send_line(client, message("mac-moving-1", "did the move work?"))

    assert recv(client) == %{
             "type" => "error",
             "reason" => "primary_unreachable",
             "message" =>
               "Fermix is moving this home to north-box; your message is kept until it is done.",
             "client_msg_id" => "mac-moving-1"
           }

    # Closed, as for an unreachable server: the app reconnects and sends again.
    assert closed?(client)
    refute_received {:gateway_ingest, _message, _opts}
    assert "primary_unreachable" in Connection.error_reasons()
  end

  test "a device with no move under way still refuses a message as request_failed", ctx do
    restart_in_role(ctx, %{role: :device, primary: "vm.example.test"},
      move_in_progress: fn -> :none end
    )

    client = hello(ctx.socket_path)
    send_line(client, message("mac-retired-2", "hello?"))

    assert %{"type" => "error", "reason" => "request_failed"} = recv(client)
  end

  # The same boot, its coordinator restarted after a runner died: the request
  # is still this boot's, and runs again as it always did.
  test "boot recovery runs again a request this boot holds", ctx do
    store_opts = [transport: "companion"] ++ ctx.store_opts
    claim_held(store_opts, "mac-mine-9", "boot-now")

    assert {:ok, {:started, %{attempt: 1}}} =
             Timeline.start_client_request("main", "mac-mine-9", "boot-now", store_opts)

    assert {:ok, %{status: "accepted", runner_epoch: "boot-now"}} =
             Timeline.abandon_client_request("main", "mac-mine-9", 1, store_opts)

    start_recovering_coordinator(ctx, store_opts, "boot-now")

    assert_receive {:gateway_ingest, message, _opts}, @arrival_ms
    assert message.content == "again"
    assert message.metadata.companion_attempt == 2

    assert {:ok, %{status: "running", runner_epoch: "boot-now"}} =
             Timeline.get_client_request("main", "mac-mine-9", ctx.store_opts)
  end

  # A resend can reach a request an earlier boot held before recovery does: it
  # is settled uncertain there, once, and its id never runs. Running it again
  # takes a new id.
  test "a resend of a request an earlier boot held ends it uncertain once, never runs", ctx do
    store_opts = [transport: "companion"] ++ ctx.store_opts
    claim_held(store_opts, "mac-held-1", "boot-earlier")

    assert {:ok, {:started, %{attempt: 1}}} =
             Timeline.start_client_request("main", "mac-held-1", "boot-earlier", store_opts)

    client = hello(ctx.socket_path)
    watcher = hello(ctx.socket_path)
    held = message("mac-held-1", "again")

    send_line(client, held)

    assert %{"type" => "accepted", "client_msg_id" => "mac-held-1", "duplicate" => true} =
             recv(client)

    ending = %{
      "type" => "turn_error",
      "turn_id" => "turn-mac-held-1",
      "code" => "uncertain_after_restart",
      "message" => "uncertain_after_restart"
    }

    assert recv(client) == ending
    assert recv(watcher) == ending

    # Settled once: the same id again (an outbox that missed the ending) is a
    # duplicate that never runs, and that client alone is told the ending again.
    send_line(client, held)

    assert %{"type" => "accepted", "client_msg_id" => "mac-held-1", "duplicate" => true} =
             recv(client)

    assert recv(client) == ending

    send_line(client, message("mac-held-2", "again"))

    assert %{"type" => "accepted", "client_msg_id" => "mac-held-2", "duplicate" => false} =
             recv(client)

    # The watcher's next line is the new request's row, not a second ending.
    assert %{"type" => "row", "client_msg_id" => "mac-held-2"} = recv(watcher)

    assert_receive {:gateway_ingest, message, _opts}, @arrival_ms
    assert message.metadata.client_msg_id == "mac-held-2"

    assert {:ok, %{status: "uncertain", attempt: 1}} =
             Timeline.get_client_request("main", "mac-held-1", ctx.store_opts)
  end

  describe "who is on the other end (SIDE-V1)" do
    test "a message from a client the daemon did not start stays an attended turn", ctx do
      message = ingested_message(ctx.socket_path, "mac-peer-1")

      assert message.metadata.caller == :independent
      assert TurnRunner.computer_use_origin(message) == :interactive
    end

    # An agent's shell command speaking the chat socket. This VM stands in for
    # it: the connection is told the daemon's process is this VM's parent, so the
    # kernel's peer pid and the real process table must place the client beneath it.
    test "a message from a client the daemon started reaches the agent unattended", ctx do
      restart_endpoint(ctx, daemon_os_pid: ParentProcess.os_pid())
      message = ingested_message(ctx.socket_path, "mac-peer-2")

      assert message.metadata.caller == :daemon_descendant
      assert TurnRunner.computer_use_origin(message) == :unattended
    end

    test "a connection the daemon cannot place is refused before the handshake", ctx do
      restart_endpoint(ctx, os: {:win32, :nt})

      {_result, log} =
        with_log(fn ->
          client = connect(ctx.socket_path)

          assert %{"type" => "error", "reason" => "unidentified_client", "message" => message} =
                   recv(client)

          assert message =~ "could not identify the process on this connection"
          assert closed?(client)
        end)

      assert log =~ "companion connection refusing a client"
    end

    # A client gone before it could be placed is nobody to refuse: the connection
    # ends quietly, as it does when it reads the socket closed.
    test "a client that hung up before it was placed is not refused" do
      path =
        Path.join(
          System.tmp_dir!(),
          "fermix-companion-#{System.unique_integer([:positive])}.sock"
        )

      on_exit(fn -> FermixTestSupport.SafeRm.rm(path) end)
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ifaddr: {:local, path}])
      {:ok, client} = :gen_tcp.connect({:local, to_charlist(path)}, 0, [:binary, active: false])
      {:ok, accepted} = :gen_tcp.accept(listener, 1_000)
      :ok = :gen_tcp.close(client)

      {_result, log} =
        with_log(fn ->
          {:ok, connection} = GenServer.start(Connection, socket: accepted)
          ref = Process.monitor(connection)
          :ok = :gen_tcp.controlling_process(accepted, connection)
          send(connection, :socket_handover)

          assert_receive {:DOWN, ^ref, :process, ^connection, :normal}, 5_000
        end)

      :gen_tcp.close(listener)
      # The capture sees every module's log while async tests run beside this
      # one, so the refusal refuted is this connection's own line.
      refute log =~ "companion connection refusing"
    end
  end

  describe "the media grant (version 3)" do
    test "a ref a row names is granted as a managed file, with the row's fields", ctx do
      append_voice_note(ctx)
      client = hello(ctx.socket_path)

      send_line(client, media_event("media_fetch", @voice_ref))

      assert recv(client) == %{
               "type" => "media_path",
               "ref" => @voice_ref,
               "path" => "/granted/#{@voice_ref}.ogg",
               "kind" => "audio",
               "mime" => "audio/ogg",
               "size_bytes" => 48_213,
               "sha256" => @voice_ref
             }

      assert_receive {:granted, media, holder}
      assert media == %{ref: @voice_ref, kind: "audio", mime: "audio/ogg", size_bytes: 48_213}
      assert [{^holder, 7}] = Registry.lookup(ctx.registry, "main")
    end

    test "a ref no row names is missing, and nothing is granted for it", ctx do
      client = hello(ctx.socket_path)

      send_line(client, media_event("media_fetch", @voice_ref))

      assert recv(client) == %{"type" => "media_missing", "ref" => @voice_ref}
      refute_received {:granted, _media, _holder}
    end

    test "a ref whose bytes the grant cannot find is missing", ctx do
      append_voice_note(ctx)
      GrantsDouble.answer(ctx.grants, fn _media -> {:error, :media_missing} end)
      client = hello(ctx.socket_path)

      send_line(client, media_event("media_fetch", @voice_ref))

      assert recv(client) == %{"type" => "media_missing", "ref" => @voice_ref}
    end

    test "a grant that fails is a request failure naming the ref, the connection kept", ctx do
      append_voice_note(ctx)
      GrantsDouble.answer(ctx.grants, fn _media -> {:error, {:media_copy_failed, :enospc}} end)
      client = hello(ctx.socket_path)

      log =
        capture_log(fn ->
          send_line(client, media_event("media_fetch", @voice_ref))

          assert recv(client) == %{
                   "type" => "error",
                   "reason" => "request_failed",
                   "message" => "{:media_copy_failed, :enospc}",
                   "ref" => @voice_ref
                 }
        end)

      assert log =~ "could not grant media #{@voice_ref}"
      send_line(client, %{"type" => "read_state", "profile_id" => "main", "read_up_to_seq" => 0})
      assert %{"type" => "read_state"} = recv(client)
    end

    test "a release reaches the grants for this connection and is never answered", ctx do
      client = hello(ctx.socket_path)
      [{connection, 7}] = Registry.lookup(ctx.registry, "main")

      send_line(client, media_event("media_release", @voice_ref))
      assert_receive {:released, @voice_ref, ^connection}

      send_line(client, %{"type" => "read_state", "profile_id" => "main", "read_up_to_seq" => 0})
      assert %{"type" => "read_state"} = recv(client)
    end

    test "a ref that is not a sha256 in lowercase hex closes the connection", ctx do
      client = hello(ctx.socket_path)

      send_line(client, media_event("media_fetch", "../" <> String.slice(@voice_ref, 0, 61)))

      assert recv(client) == %{"type" => "error", "reason" => "invalid_field", "field" => "ref"}
      assert closed?(client)
      refute_received {:granted, _media, _holder}
    end

    test "another profile is refused and the connection kept", ctx do
      append_voice_note(ctx)
      client = hello(ctx.socket_path)

      for type <- ~w(media_fetch media_release) do
        send_line(client, %{media_event(type, @voice_ref) | "profile_id" => "work"})
        assert recv(client) == %{"type" => "error", "reason" => "unsupported_profile"}
      end

      refute_received {:granted, _media, _holder}
      refute_received {:released, _ref, _holder}
      send_line(client, %{"type" => "read_state", "profile_id" => "main", "read_up_to_seq" => 0})
      assert %{"type" => "read_state"} = recv(client)
    end
  end

  # M66: the gateway's enrichment writes a message's text to its row; a Mac
  # message has nothing to transcribe, so its row is unchanged and nothing is
  # announced, and a text that did change is announced to every connection
  # (each in the window reads version 3's `row_updated`).
  test "an enrichment announces row_updated only when it changed the row's text", ctx do
    old = hello(ctx.socket_path, 7)
    new = hello(ctx.socket_path, 8)

    send_line(new, message("mac-enrich", "pick up milk"))
    assert %{"type" => "accepted", "client_msg_id" => "mac-enrich"} = recv(new)
    assert %{"type" => "row", "server_seq" => seq} = recv(new)
    assert %{"type" => "row", "server_seq" => ^seq} = recv(old)
    assert_receive {:gateway_ingest, message, gateway_opts}, 2_000

    # Whatever the enrichment announces reaches each connection before the
    # read state a client asks for after it.
    enrich = gateway_opts[:ingest_enriched_fn]
    assert :ok = enrich.(message)
    send_line(old, %{"type" => "read_state", "profile_id" => "main", "read_up_to_seq" => 0})
    assert %{"type" => "read_state"} = recv(new)
    assert %{"type" => "read_state"} = recv(old)

    assert :ok = enrich.(%{message | content: "Pick up milk and eggs"})
    send_line(old, %{"type" => "read_state", "profile_id" => "main", "read_up_to_seq" => 0})

    for client <- [new, old] do
      assert recv(client) == %{
               "type" => "row_updated",
               "profile_id" => "main",
               "server_seq" => seq
             }

      assert %{"type" => "read_state"} = recv(client)
    end
  end

  # M75 D14: the hello carries the home's primary epoch, read when the hello
  # arrives; a client that has seen a higher one met the engine this copy of
  # the home moved to, and is served nothing.
  @primary_role %{role: :primary, primary: nil}
  @device_role %{role: :device, primary: "aws i-0f3b1c"}

  describe "the primary epoch" do
    test "server_hello carries the home's epoch; a lower or absent one is served", ctx do
      for seen <- [nil, 1, 2] do
        client = connect(ctx.socket_path)
        epoch = if seen, do: %{"primary_epoch" => seen}, else: %{}
        send_line(client, Map.merge(%{"type" => "client_hello", "protocol_version" => 7}, epoch))

        assert recv(client) == %{
                 "type" => "server_hello",
                 "min_version" => 7,
                 "max_version" => 10,
                 "primary_epoch" => 2,
                 "role" => "primary",
                 "commands" => CommandRegistry.catalog()
               }

        leave(ctx, client)
      end
    end

    test "the primary refuses a client that has seen a higher epoch, and closes", ctx do
      restart_with_epoch(ctx, fn -> {:ok, 2} end, @primary_role)
      client = connect(ctx.socket_path)

      send_line(client, %{"type" => "client_hello", "protocol_version" => 7, "primary_epoch" => 3})

      assert recv(client) == %{
               "type" => "error",
               "reason" => "stale_primary",
               "message" =>
                 "This engine is at epoch 2; you have seen epoch 3: " <>
                   "the primary moved, reconnect to the current one"
             }

      assert closed?(client)
    end

    # A device-role engine's home is a retired copy of the primary, or was never
    # one: refusing a lower primary is the client's rule, so the device
    # announces its epoch and refuses no client for having met a later one.
    test "a device-role engine announces its epoch and refuses no client", ctx do
      restart_with_epoch(ctx, fn -> {:ok, 2} end, @device_role)

      for seen <- [3, 2, nil] do
        client = connect(ctx.socket_path)
        epoch = if seen, do: %{"primary_epoch" => seen}, else: %{}
        send_line(client, Map.merge(%{"type" => "client_hello", "protocol_version" => 7}, epoch))

        assert recv(client) == %{
                 "type" => "server_hello",
                 "min_version" => 7,
                 "max_version" => 10,
                 "primary_epoch" => 2,
                 "role" => "device",
                 "commands" => CommandRegistry.catalog()
               }

        leave(ctx, client)
      end
    end

    test "a home with no epoch announces none and refuses none", ctx do
      restart_with_epoch(ctx, fn -> :absent end)
      client = connect(ctx.socket_path)

      send_line(client, %{"type" => "client_hello", "protocol_version" => 7, "primary_epoch" => 3})

      assert recv(client) == %{
               "type" => "server_hello",
               "min_version" => 7,
               "max_version" => 10,
               "role" => "primary",
               "commands" => CommandRegistry.catalog()
             }
    end

    test "an epoch the daemon cannot read refuses the hello by name", ctx do
      unreadable = {:epoch, {:invalid_epoch, "/home/mobile/primary_epoch", ~s("x\n")}}
      restart_with_epoch(ctx, fn -> {:error, unreadable} end)
      client = connect(ctx.socket_path)
      send_line(client, %{"type" => "client_hello", "protocol_version" => 7})

      assert %{"type" => "error", "reason" => "primary_epoch_unavailable", "message" => message} =
               recv(client)

      assert message =~ "invalid_epoch"
      assert closed?(client)
    end
  end

  test "the exported protocol documents every error reason the socket sends" do
    protocol = File.read!(Application.app_dir(:fermix_core, "priv/companion/PROTOCOL.md"))

    for reason <- Connection.error_reasons() do
      assert protocol =~ "`#{reason}`", "PROTOCOL.md does not document error #{reason}"
    end
  end

  defp append_voice_note(ctx) do
    ref = %{
      "ref" => @voice_ref,
      "sha256" => @voice_ref,
      "kind" => "audio",
      "mime" => "audio/ogg",
      "size_bytes" => 48_213
    }

    assert {:ok, _row} =
             Timeline.append(
               "main",
               %{role: "user", content: "", kind: "media", media_refs: [ref]},
               ctx.store_opts
             )
  end

  defp media_event(type, ref), do: %{"type" => type, "profile_id" => "main", "ref" => ref}

  defp append_rows(ctx, count) do
    Enum.each(1..count, fn index ->
      assert {:ok, _row} =
               Timeline.append(
                 "main",
                 %{role: "assistant", content: "row #{index}"},
                 ctx.store_opts
               )
    end)
  end

  defp forward(test_pid) do
    receive do
      message -> send(test_pid, message)
    end

    forward(test_pid)
  end

  defp hello(path, version \\ 7, fields \\ %{}) do
    client = connect(path)

    send_line(
      client,
      Map.merge(%{"type" => "client_hello", "protocol_version" => version}, fields)
    )

    assert %{"type" => "server_hello"} = recv(client)
    client
  end

  # The only client leaves, and the next finds its place free: the endpoint
  # counts a connection until that has read the close. The connection lists this
  # test among its watchers first: a monitor still on its way when the close
  # ends the connection answers `:noproc`.
  defp leave(ctx, client) do
    supervisor = Keyword.fetch!(ctx.endpoint_opts, :connection_supervisor)
    [{_id, connection, _type, _modules}] = DynamicSupervisor.which_children(supervisor)
    ref = Process.monitor(connection)
    assert {:monitored_by, watchers} = Process.info(connection, :monitored_by)
    assert self() in watchers
    :ok = :gen_tcp.close(client)
    assert_receive {:DOWN, ^ref, :process, ^connection, :normal}, @arrival_ms
  end

  # The endpoint again, taking `clients` connections at once.
  defp restart_endpoint_for(ctx, clients) do
    stop_supervised!(Endpoint)
    start_supervised!({Endpoint, Keyword.put(ctx.endpoint_opts, :max_clients, clients)})
  end

  # The `accepted` for `id`, past the rows another connection's message announced.
  defp accepted!(client, id, rows \\ 0) when rows < 20 do
    case recv(client) do
      %{"type" => "accepted", "client_msg_id" => ^id} -> :ok
      %{"type" => "row"} -> accepted!(client, id, rows + 1)
    end
  end

  # An email draft as an `email_drafts` block carries it.
  defp draft do
    body = "Hi Anna,\n\nThursday at 12:30?\n\nSam"

    %{
      "draft_id" => "dr_0a1b2c3d4e",
      "from" => %{"plugin" => "gmail", "name" => "Gmail", "address" => "me@example.com"},
      "to" => ["anna@example.com"],
      "subject" => "Lunch on Thursday",
      "body" => body,
      "text" =>
        "Email draft from Gmail (me@example.com), not sent\n\n- To: anna@example.com\n" <>
          "- Subject: Lunch on Thursday\n\n" <> body
    }
  end

  # A place and an event as a reply's blocks carry them.
  defp place,
    do: %{"name" => "Example Coffee", "location" => %{"latitude" => 1, "longitude" => 2}}

  defp event_card do
    %{
      "event_id" => "evt_k2m4q7xd3np5rtwa",
      "title" => "Dentist",
      "kind" => "appointment",
      "date" => "2026-11-13",
      "time" => "10:30",
      "timezone" => "America/New_York",
      "status" => "active",
      "change" => "stored",
      "when" => "Friday, November 13 at 10:30 AM EST"
    }
  end

  # A follow-up's card (version 5) as core announces it.
  defp follow_up_card do
    %{
      "t" => "proposal",
      "profile_id" => "main",
      "proposal" => %{
        "proposal_id" => "cft_1",
        "state" => "waiting",
        "task" => %{"job_id" => "job_1", "name" => "Codex review"},
        "created_at" => "2026-10-30T12:00:00Z",
        "expires_at" => "2026-10-30T12:30:00Z",
        "status_sentence" => "Waiting for your answer; it runs only if you confirm.",
        "summary" => "Watcher codex-limits wants to run its follow-up.",
        "outside" => %{},
        "follow_up" => %{
          "asks" => "run",
          "name" => "Codex review",
          "instructions" => "Review the last day's commits.",
          "tools" => ["codex_run"],
          "reports_to" => "this chat"
        }
      }
    }
  end

  # The endpoint again, with `connection_opts` added to the ones setup gave it.
  # The Always On watch (`Home.StatusWatch`) with a read of the test's: an
  # Agent the test changes, and no timer of its own.
  defp start_watch!(read_value) do
    {:ok, read} = Agent.start_link(fn -> read_value end)

    watch =
      start_supervised!(
        {StatusWatch,
         name: nil,
         read: fn -> Agent.get(read, & &1) end,
         timer: fn _message, _delay -> make_ref() end,
         cancel_timer: fn _ref -> false end,
         clock_monitor: false},
        id: {:status_watch, System.unique_integer([:positive])}
      )

    {watch, read}
  end

  # The watch handled every message sent before, and the read a change asks
  # for, which it sends itself behind them.
  defp settle_watch(watch) do
    _state = :sys.get_state(watch)
    _state = :sys.get_state(watch)
  end

  # Each client's next line is the answer to its read_state: nothing came
  # before it.
  defp assert_nothing_before_read_state(clients) do
    for client <- clients do
      send_line(client, %{"type" => "read_state", "profile_id" => "main", "read_up_to_seq" => 0})
      assert %{"type" => "read_state"} = recv(client)
    end
  end

  defp restart_endpoint(ctx, connection_opts) do
    stop_supervised!(Endpoint)

    ctx.endpoint_opts
    |> Keyword.update!(:connection_opts, &(&1 ++ connection_opts))
    |> then(&start_supervised!({Endpoint, &1}))
  end

  # The endpoint again, its connections reading the primary epoch from `read`
  # in an engine of `role` (`Home.Role`'s record, as `:engine_role` stands in).
  defp restart_with_epoch(ctx, read, role \\ @primary_role) do
    stop_supervised!(Endpoint)

    connection_opts =
      ctx.endpoint_opts
      |> Keyword.fetch!(:connection_opts)
      |> Keyword.put(:primary_epoch, read)
      |> Keyword.update!(:request_opts, &Keyword.put(&1, :engine_role, role))

    ctx.endpoint_opts
    |> Keyword.put(:connection_opts, connection_opts)
    |> then(&start_supervised!({Endpoint, &1}))
  end

  # One `msg` on a fresh, handshaken connection; hands back the message the
  # Gateway was given.
  defp ingested_message(path, client_msg_id) do
    client = hello(path)
    send_line(client, message(client_msg_id, "take a screenshot"))
    assert %{"type" => "accepted", "client_msg_id" => ^client_msg_id} = recv(client)
    assert_receive {:gateway_ingest, message, _opts}, 2_000
    message
  end

  # A request claimed by the boot `epoch`, as this socket would have sent it.
  defp claim_held(store_opts, client_msg_id, epoch) do
    payload = client_msg_id |> message("again") |> Map.delete("type")

    assert {:ok, {:claimed, _request}} =
             Timeline.claim_client_request(
               "main",
               client_msg_id,
               "msg",
               payload,
               store_opts ++ [runner_epoch: epoch]
             )
  end

  # The endpoint again, its connections in an engine of `role` (`Home.Role`'s
  # record, as `:engine_role` stands in).
  defp restart_in_role(ctx, role, extra \\ []) do
    stop_supervised!(Endpoint)

    connection_opts =
      ctx.endpoint_opts
      |> Keyword.fetch!(:connection_opts)
      |> Keyword.update!(:request_opts, &Keyword.put(&1, :engine_role, role))
      |> Keyword.merge(extra)

    ctx.endpoint_opts
    |> Keyword.put(:connection_opts, connection_opts)
    |> then(&start_supervised!({Endpoint, &1}))
  end

  # A coordinator for `epoch` whose boot recovery runs at once through this
  # socket's recovery path, on a primary engine whose home has no primary
  # epoch yet; `extra` overrides any of that.
  defp start_recovering_coordinator(ctx, store_opts, epoch, extra \\ []) do
    queue_owner = ctx.queue_owner
    turns = ctx.turns

    recover = fn row, context, opts ->
      Connection.recover_request(
        row,
        context,
        opts ++ [gateway: GatewayStub, agent_server: queue_owner, settlement_owner: turns]
      )
    end

    options =
      Keyword.merge(
        [
          name: nil,
          boot_epoch: epoch,
          store_opts: store_opts,
          recover_request: recover,
          primary_epoch: fn -> :absent end,
          engine_role: %{role: :primary, primary: nil},
          recovery_launcher: fn task -> {:ok, spawn(task)} end
        ],
        extra
      )

    start_supervised!({RequestCoordinator, options}, id: :recovering_coordinator)
  end

  defp message(client_msg_id, text) do
    %{
      "type" => "msg",
      "client_msg_id" => client_msg_id,
      "profile_id" => "main",
      "text" => text,
      "attach_ids" => []
    }
  end

  defp connect(path) do
    {:ok, socket} =
      :gen_tcp.connect({:local, String.to_charlist(path)}, 0, [
        :binary,
        active: false,
        packet: :line,
        buffer: 128 * 1_024
      ])

    socket
  end

  defp send_line(socket, map), do: :ok = :gen_tcp.send(socket, Jason.encode!(map) <> "\n")

  # Whether the calling process is, or was started by, a connection under this
  # test's own connection supervisor (a telemetry handler runs in the emitter).
  defp own_connection?(connections) do
    emitters = [self() | Process.get(:"$callers", [])]

    case Process.whereis(connections) do
      nil ->
        false

      _supervisor ->
        connections
        |> DynamicSupervisor.which_children()
        |> Enum.any?(fn {_id, pid, _type, _modules} -> pid in emitters end)
    end
  end

  defp recv(socket) do
    {:ok, line} = :gen_tcp.recv(socket, 0, @arrival_ms)
    Jason.decode!(line)
  end

  defp closed?(socket), do: :gen_tcp.recv(socket, 0, @arrival_ms) == {:error, :closed}

  defp durable_store(id, durable) do
    start_supervised!(
      {Approvals,
       name: nil,
       schedule: fn _message, _delay -> make_ref() end,
       announce: fn _profile, _card, _audience -> :ok end,
       durable: durable},
      id: id
    )
  end
end
