defmodule FermixChannels.Mobile.PhoneListChannelTest do
  @moduledoc """
  A phone's list channel end to end (M85 E4): the phone's real
  `Mobile.Session` through the Noise `IK` handshake and codec, its peer and
  the desktop's companion family with one channel, the pump, and an ordinary
  `Companion.Connection` in the lists scope on the primary, with the owner's
  lists and trips (M89 §06, from companion 8) in a throwaway repo, and live
  dictation (companion 9). What is stood in for is the trust store's row, the
  router a phone's `msg` is handed to and the provider that hears a dictation.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixChannels.Companion.Approvals
  alias FermixChannels.Companion.ChecklistNotifier
  alias FermixChannels.Companion.Connection
  alias FermixChannels.Companion.Endpoint
  alias FermixChannels.Desktop.Companion
  alias FermixChannels.Desktop.CompanionPump
  alias FermixChannels.Desktop.Peer
  alias FermixChannels.Desktop.Supervisor, as: DesktopSupervisor
  alias FermixChannels.Mobile.DeviceRegistry
  alias FermixChannels.Mobile.DeviceStore.Device
  alias FermixChannels.Mobile.EventRouter
  alias FermixChannels.Mobile.Noise
  alias FermixChannels.Mobile.Protocol
  alias FermixChannels.Test.SessionDriver, as: Driver
  alias FermixCore.Checklists.Registry, as: ChecklistRegistry
  alias FermixCore.Coding.Home.Service, as: CodeService
  alias FermixCore.Memory.Repo
  alias FermixCore.Trips.Registry, as: TripRegistry

  @phone_id "2a9b8c7d-6e5f-4a3b-9c2d-1e0f9a8b7c6d"
  @seen ~U[2026-11-09 08:00:00Z]
  @one_channel "One list channel is open from this phone."

  @owner_turn %{
    agent_name: "main",
    conversation_key: {"companion", "main", :root},
    source_trust: :operator,
    computer_use_origin: :interactive,
    channel: "companion",
    outside_sources: MapSet.new()
  }

  # A provider ready to go live, whose stream hears one sentence.
  defmodule Hears do
    use GenServer

    alias FermixCore.Transcription.Segment

    def name, do: :openai
    def capabilities, do: %{live?: true}
    def configured?(_opts), do: :ok
    def open_live(consumer, _opts), do: GenServer.start(__MODULE__, consumer)

    @impl true
    def init(consumer) do
      Process.monitor(consumer)
      {:ok, consumer}
    end

    # As a real stream does, it ends with whoever it hears for.
    @impl true
    def handle_info({:DOWN, _ref, :process, consumer, _reason}, consumer),
      do: {:stop, :normal, consumer}

    @impl true
    def handle_cast({:push_pcm, pcm}, consumer) do
      words = %Segment{text: "Pick up pears", t0_ms: 0, t1_ms: 100, final?: false}
      send(consumer, {:transcript_segment, self(), words})
      send(consumer, {:transcript_audio_taken, self(), byte_size(pcm)})
      {:noreply, consumer}
    end

    def handle_cast(:finish, consumer) do
      send(consumer, {:transcript_stream_closed, self(), %{}})
      {:stop, :normal, consumer}
    end
  end

  setup do
    suffix = System.unique_integer([:positive])
    peers = Module.concat(__MODULE__, "Peers#{suffix}")
    peer_supervisor = Module.concat(__MODULE__, "PeerSupervisor#{suffix}")
    tunnels = Module.concat(__MODULE__, "Tunnels#{suffix}")

    start_supervised!(
      {DesktopSupervisor,
       name: nil, registry: peers, peer_supervisor: peer_supervisor, tunnel_supervisor: tunnels}
    )

    registry =
      start_supervised!(
        {DeviceRegistry,
         name: Module.concat(__MODULE__, "Registry#{suffix}"),
         authorize_device: fn _store, id -> {:ok, row(id)} end,
         delete_device: fn _store, _id -> :ok end,
         revoke_requests: fn _id -> :ok end}
      )

    companion = primary_companion!(suffix)

    %{
      gateway: Noise.generate_keypair(),
      phone: Noise.generate_keypair(),
      peers: peers,
      peer_supervisor: peer_supervisor,
      tunnels: tunnels,
      registry: registry,
      companion: companion
    }
  end

  test "the authenticated hello records Code notice support and hands that binding to the Code channel",
       ctx do
    code_ready!(ctx)
    parent = self()

    update = fn :store, id, attrs ->
      send(parent, {:device_update, attrs})

      {:ok,
       struct!(
         Device,
         Map.merge(
           %{
             device_id: id,
             name: "Garden",
             model: "phone",
             kind: :phone,
             noise_pk: ctx.phone.public,
             created_at: @seen
           },
           attrs
         )
       )}
    end

    {driver, client, ack} =
      ready_phone_with_ack!(ctx,
        hello_ack_builder: nil,
        update_device: update,
        test_hello_fields: %{"caps" => %{"coding" => %{"version" => 2, "notices_v" => 1}}}
      )

    assert_received {:device_update, %{code_notices: 1}}
    assert ack["caps"]["coding"]["notices_v"] == 1

    client =
      Driver.client_send(
        driver,
        client,
        "companion_open",
        %{"channel" => 2, "scope" => "code"},
        2
      )

    hello =
      Jason.encode!(%{
        type: "client_hello",
        protocol_version: 8,
        scope: "code",
        coding_v: 2,
        notices_v: 1
      })

    client =
      Driver.client_send(
        driver,
        client,
        "companion_line",
        %{"channel" => 2, "index" => 0, "last" => true},
        3,
        hello
      )

    {frames, _} = Driver.client_receive(driver, client)
    assert [%{"type" => "coding_hello", "notices_v" => 1} = response] = lines(frames)
    refute inspect(response) =~ "noise_pk"
  end

  # That it can start a session of any harness, and what it draws: what is left of a plan, fast
  # mode, a session that is compressed, a harness's commands and skills, a no that says why, a
  # stop of one step, the folders a session works in beside its own, a way back to an
  # earlier message, a goal, and a run's session whose folder waits for approval.
  test "what a phone says it can do in Code is told back, and nothing of what it does not say",
       ctx do
    code_ready!(ctx)

    for {more, taken} <- [
          {%{"agents_v" => 1}, %{"agents_v" => 1}},
          {%{"usage_v" => 1}, %{"usage_v" => 1}},
          {%{"agents_v" => 1, "usage_v" => 1}, %{"agents_v" => 1, "usage_v" => 1}},
          {%{"usage_v" => 2}, %{}},
          {%{"usage_v" => 1, "fast_v" => 1}, %{"usage_v" => 1, "fast_v" => 1}},
          {%{"fast_v" => true}, %{}},
          {%{"compact_v" => 1}, %{"compact_v" => 1}},
          {%{"commands_v" => 1}, %{"commands_v" => 1}},
          {%{"reason_v" => 1}, %{"reason_v" => 1}},
          {%{"stop_step_v" => 1}, %{"stop_step_v" => 1}},
          {%{"folders_v" => 1}, %{"folders_v" => 1}},
          {%{"rewind_v" => 1}, %{"rewind_v" => 1}},
          {%{"goal_v" => 1}, %{"goal_v" => 1}},
          {%{"runs_v" => 1}, %{"runs_v" => 1}},
          {%{}, %{}}
        ] do
      asked = Map.put(more, "version", 2)

      {_driver, _client, ack} =
        ready_phone_with_ack!(ctx,
          hello_ack_builder: nil,
          test_hello_fields: %{"caps" => %{"coding" => asked}}
        )

      assert ack["caps"]["coding"] == Map.put(taken, "version", 2)
    end
  end

  test "one explicitly negotiated Code channel runs beside the unchanged list channel", ctx do
    code_ready!(ctx)

    {driver, client, ack} =
      ready_phone_with_ack!(ctx,
        hello_ack_builder: nil,
        test_hello_fields: %{"caps" => %{"coding" => %{"version" => 2}}}
      )

    assert %{"version" => 2} = ack["caps"]["coding"]
    client = open!(driver, client, 1, 2)

    {[list], client} =
      line!(driver, client, %{"type" => "client_hello", "protocol_version" => 8}, 3)

    assert list["type"] == "server_hello"

    client =
      Driver.client_send(
        driver,
        client,
        "companion_open",
        %{"channel" => 2, "scope" => "code"},
        4
      )

    fields = %{"channel" => 2, "index" => 0, "last" => true}

    hello =
      Jason.encode!(%{type: "client_hello", protocol_version: 8, scope: "code", coding_v: 2})

    client = Driver.client_send(driver, client, "companion_line", fields, 5, hello)
    {frames, client} = Driver.client_receive(driver, client)
    assert [%{"type" => "coding_hello", "targets" => [target]}] = lines(frames)
    refute target["continued"]

    client =
      Driver.client_send(
        driver,
        client,
        "companion_open",
        %{"channel" => 3, "scope" => "code"},
        6
      )

    {[{close, <<>>}], client} = Driver.client_receive(driver, client)
    assert %{"channel" => 3, "t" => "companion_close"} = close

    {[index], _} =
      line!(driver, client, %{"type" => "checklists_pull", "profile_id" => "main"}, 7)

    assert index["type"] == "checklists"
  end

  # The wire's own bytes, both ways: what `Desktop.CodeDeflateTest` holds
  # with the test as the session.
  test "a phone that asks for packed Code lines sends and is sent them", ctx do
    code_ready!(ctx)

    {driver, client, _ack} =
      ready_phone_with_ack!(ctx,
        hello_ack_builder: nil,
        test_hello_fields: %{"caps" => %{"coding" => %{"version" => 2}}}
      )

    asked = %{"channel" => 2, "scope" => "code", "deflate" => true}
    client = Driver.client_send(driver, client, "companion_open", asked, 2)
    hello = %{type: "client_hello", protocol_version: 8, scope: "code", coding_v: 2}
    packed = %{"channel" => 2, "index" => 0, "last" => true, "z" => "deflate"}
    bytes = hello |> Jason.encode!() |> :zlib.zip()
    client = Driver.client_send(driver, client, "companion_line", packed, 3, bytes)
    {frames, client} = Driver.client_receive(driver, client)
    assert [%{"type" => "coding_hello"}] = lines(frames)

    [connection] =
      for {_, pid, _, [Connection]} <- DynamicSupervisor.which_children(ctx.tunnels), do: pid

    line = Jason.encode!(%{"type" => "coding_page", "text" => String.duplicate("lantern ", 900)})
    :ok = :gen_tcp.send(:sys.get_state(connection).socket, [line, "\n"])
    {[{header, bytes}], _client} = Driver.client_receive(driver, client)
    assert %{"t" => "companion_line", "channel" => 2, "z" => "deflate", "last" => true} = header
    assert :zlib.unzip(bytes) == line
  end

  test "a phone without the capability cannot open Code", ctx do
    {driver, client} = ready_phone!(ctx)

    client =
      Driver.client_send(
        driver,
        client,
        "companion_open",
        %{"channel" => 2, "scope" => "code"},
        2
      )

    {[{close, <<>>}], _} = Driver.client_receive(driver, client)
    assert %{"channel" => 2, "t" => "companion_close"} = close
  end

  test "the phone opens its channel, pulls the index and a list, and edits via the phone", ctx do
    list_id = groceries!(ctx)
    {driver, client} = ready_phone!(ctx)

    client = open!(driver, client, 1, 2)

    {[server_hello], client} =
      line!(driver, client, %{"type" => "client_hello", "protocol_version" => 7}, 3)

    assert %{"type" => "server_hello"} = server_hello

    {[index], client} =
      line!(driver, client, %{"type" => "checklists_pull", "profile_id" => "main"}, 4)

    assert %{"type" => "checklists", "lists" => [%{"list_id" => ^list_id}]} = index

    pull = %{"type" => "checklist_pull", "profile_id" => "main", "list_id" => list_id}
    {[list], client} = line!(driver, client, pull, 5)
    assert %{"type" => "checklist", "list" => %{"list_id" => ^list_id, "rev" => 1}} = list

    edit = %{
      "type" => "checklist_edit",
      "client_msg_id" => "phone-add-1",
      "profile_id" => "main",
      "list_id" => list_id,
      "op" => %{"op" => "add", "text" => "Eggs"}
    }

    {[accepted], _client} = line!(driver, client, edit, 6)

    assert %{"type" => "accepted", "client_msg_id" => "phone-add-1", "duplicate" => false} =
             accepted

    {:ok, %{rows: rows}} =
      ChecklistRegistry.device_list(list_id, false, :independent, ctx.companion.checklist_opts)

    assert %{made_via: "phone"} = Enum.find(rows, &(&1.text == "Eggs"))
  end

  test "a phone's turn says it draws lists once its channel pulled the index", ctx do
    {driver, client} = ready_phone!(ctx)
    client = send_msg(driver, client, "before-pull", 2)
    assert_receive {:routed, %{type: "msg"} = before}, 2_000
    refute Map.get(before, :draws_lists)

    client = open!(driver, client, 1, 3)

    {[%{"type" => "server_hello"}], client} =
      line!(driver, client, %{"type" => "client_hello", "protocol_version" => 7}, 4)

    {[%{"type" => "checklists"}], client} =
      line!(driver, client, %{"type" => "checklists_pull", "profile_id" => "main"}, 5)

    _client = send_msg(driver, client, "after-pull", 6)
    assert_receive {:routed, %{type: "msg", draws_lists: true}}, 2_000
  end

  test "a second channel from the phone is closed with its sentence, and the session stays open",
       ctx do
    {driver, client} = ready_phone!(ctx)
    client = open!(driver, client, 1, 2)

    client = Driver.client_send(driver, client, "companion_open", %{"channel" => 2}, 3)
    {[{close, <<>>}], client} = Driver.client_receive(driver, client)

    assert close == %{
             "v" => Protocol.protocol_version(),
             "t" => "companion_close",
             "seq" => close["seq"],
             "channel" => 2,
             "reason" => @one_channel
           }

    {[hello], _client} =
      line!(driver, client, %{"type" => "client_hello", "protocol_version" => 7}, 4)

    assert %{"type" => "server_hello"} = hello
  end

  test "a phone's channel refuses a msg as unknown, closing the channel and not the session",
       ctx do
    {driver, client} = ready_phone!(ctx)
    client = open!(driver, client, 1, 2)

    {_hello, client} =
      line!(driver, client, %{"type" => "client_hello", "protocol_version" => 7}, 3)

    msg = %{
      "type" => "msg",
      "client_msg_id" => "m-1",
      "profile_id" => "main",
      "text" => "hi",
      "attach_ids" => []
    }

    client =
      Driver.client_send(
        driver,
        client,
        "companion_line",
        %{"channel" => 1, "index" => 0, "last" => true},
        4,
        Jason.encode!(msg)
      )

    {frames, client} = receive_until_close(driver, client)
    assert [%{"type" => "error", "reason" => "unknown_event", "event" => "msg"}] = lines(frames)
    assert %{"t" => "companion_close", "channel" => 1} = frames |> List.last() |> elem(0)

    client = Driver.client_send(driver, client, "ping", %{}, 5)
    assert {[{%{"t" => "pong"}, <<>>}], _client} = Driver.client_receive(driver, client)
  end

  test "a phone's hello_ack says it has lists and trips", ctx do
    {_driver, _client, ack} = ready_phone_with_ack!(ctx, hello_ack_builder: nil)
    assert ack["caps"]["lists"] == true
    assert ack["caps"]["trips"] == true
  end

  # A computer's lists, trips and dictation ride its companion tunnel, so its
  # hello_ack names none of them.
  test "a computer's hello_ack names no list channel, and no dictation on one", ctx do
    test_pid = self()
    supervisor = ctx.peer_supervisor

    {_driver, _client, ack} =
      ready_phone_with_ack!(ctx,
        hello_ack_builder: nil,
        find_device: fn :store, _key -> {:ok, %{row(@phone_id) | kind: :desktop}} end,
        record_engine_version: fn _id, _version, _at -> :ok end,
        start_desktop_peer: fn opts ->
          send(test_pid, :computer_peer)
          Peer.start(supervisor, Keyword.put(opts, :families, %{}))
        end
      )

    assert_receive :computer_peer
    assert %{"caps" => %{"computer" => %{}} = caps} = ack
    assert Map.take(caps, ["lists", "trips", "dictation"]) == %{}
  end

  # -- the owner's trips on the same channel (M89 §06) ---------------------------------

  test "the phone pulls the trips index and a trip at companion 8, and edits via the phone",
       ctx do
    trip_id = varonne!(ctx)
    {driver, client} = ready_phone!(ctx)
    client = open!(driver, client, 1, 2)

    {[server_hello], client} =
      line!(driver, client, %{"type" => "client_hello", "protocol_version" => 8}, 3)

    assert %{"type" => "server_hello"} = server_hello

    index_pull = %{"type" => "trips_pull", "profile_id" => "main"}
    {[index], client} = line!(driver, client, index_pull, 4)
    assert %{"type" => "trips", "trips" => [%{"trip_id" => ^trip_id, "days" => 2}]} = index

    pull = %{"type" => "trip_pull", "profile_id" => "main", "trip_id" => trip_id}
    {[%{"type" => "trip", "trip" => trip}], client} = line!(driver, client, pull, 5)
    assert %{"trip_id" => ^trip_id, "rev" => 1, "rows" => rows} = trip
    [%{"kind" => "day", "row_id" => day_id} | _rows] = rows

    edit = %{
      "type" => "trip_edit",
      "client_msg_id" => "phone-trip-1",
      "profile_id" => "main",
      "trip_id" => trip_id,
      "op" => %{"op" => "add", "text" => "Fish market", "day_id" => day_id, "time" => "08:30"}
    }

    {[accepted], _client} = line!(driver, client, edit, 6)

    assert %{"type" => "accepted", "client_msg_id" => "phone-trip-1", "duplicate" => false} =
             accepted

    {:ok, %{rows: stored}} =
      TripRegistry.device_trip(trip_id, false, :independent, ctx.companion.trip_opts)

    assert %{made_via: "phone"} = Enum.find(stored, &(&1.text == "Fish market"))
    assert %{made_via: "chat"} = Enum.find(stored, &(&1.text == "Boat to the lighthouse"))
  end

  test "a channel at companion 7 is refused a trip event as unknown, and the session stays open",
       ctx do
    {driver, client} = ready_phone!(ctx)
    client = open!(driver, client, 1, 2)

    {_hello, client} =
      line!(driver, client, %{"type" => "client_hello", "protocol_version" => 7}, 3)

    pull = Jason.encode!(%{"type" => "trips_pull", "profile_id" => "main"})
    fields = %{"channel" => 1, "index" => 0, "last" => true}
    client = Driver.client_send(driver, client, "companion_line", fields, 4, pull)

    {frames, client} = receive_until_close(driver, client)
    assert [%{"reason" => "unknown_event", "event" => "trips_pull"}] = lines(frames)
    assert %{"t" => "companion_close", "channel" => 1} = frames |> List.last() |> elem(0)

    client = Driver.client_send(driver, client, "ping", %{}, 5)
    assert {[{%{"t" => "pong"}, <<>>}], _client} = Driver.client_receive(driver, client)
  end

  test "a phone dictates on its channel at companion 9, told so by its hello_ack", ctx do
    {driver, client, ack} = ready_phone_with_ack!(ctx, hello_ack_builder: nil)
    assert ack["caps"]["dictation"] == true
    client = open!(driver, client, 1, 2)

    {[%{"type" => "server_hello"}], client} =
      line!(driver, client, %{"type" => "client_hello", "protocol_version" => 9}, 3)

    start = %{"type" => "dictation_start", "dictation_id" => "d1"}
    {[started], client} = line!(driver, client, start, 4)

    assert started == %{
             "type" => "dictation_started",
             "dictation_id" => "d1",
             "provider" => "OpenAI"
           }

    sound = Base.encode64(:binary.copy(<<0, 0>>, 1_600))
    audio = %{"type" => "dictation_audio", "dictation_id" => "d1", "audio" => sound}
    {[words], client} = line!(driver, client, audio, 5)

    assert words == %{
             "type" => "dictation_text",
             "dictation_id" => "d1",
             "text" => "Pick up pears"
           }

    finish = %{"type" => "dictation_finish", "dictation_id" => "d1"}
    {[ended], client} = line!(driver, client, finish, 6)
    assert ended == %{"type" => "dictation_ended", "dictation_id" => "d1", "reason" => "done"}

    # The channel is the lists' still.
    {[index], _client} =
      line!(driver, client, %{"type" => "checklists_pull", "profile_id" => "main"}, 7)

    assert index["type"] == "checklists"
  end

  test "a dictation and its provider's stream end with the phone's session", ctx do
    {driver, client} = ready_phone!(ctx)
    client = open!(driver, client, 1, 2)

    {[%{"type" => "server_hello"}], client} =
      line!(driver, client, %{"type" => "client_hello", "protocol_version" => 9}, 3)

    start = %{"type" => "dictation_start", "dictation_id" => "d1"}
    {[%{"type" => "dictation_started"}], client} = line!(driver, client, start, 4)
    sound = Base.encode64(:binary.copy(<<0, 0>>, 1_600))
    audio = %{"type" => "dictation_audio", "dictation_id" => "d1", "audio" => sound}
    {[%{"type" => "dictation_text"}], _client} = line!(driver, client, audio, 5)

    [connection] =
      for {_, pid, _, [Connection]} <- DynamicSupervisor.which_children(ctx.tunnels), do: pid

    %{dictation: %{pid: dictation}} = :sys.get_state(connection)
    %{session: stream} = :sys.get_state(dictation)
    gone = for pid <- [connection, dictation, stream], do: Process.monitor(pid)
    Process.unlink(driver)
    Process.exit(driver, :kill)
    for ref <- gone, do: assert_receive({:DOWN, ^ref, :process, _pid, _reason}, 10_000)
  end

  test "a channel at companion 8 is refused a dictation as unknown, and the session stays open",
       ctx do
    {driver, client} = ready_phone!(ctx)
    client = open!(driver, client, 1, 2)

    {_hello, client} =
      line!(driver, client, %{"type" => "client_hello", "protocol_version" => 8}, 3)

    start = Jason.encode!(%{"type" => "dictation_start", "dictation_id" => "d1"})
    fields = %{"channel" => 1, "index" => 0, "last" => true}
    client = Driver.client_send(driver, client, "companion_line", fields, 4, start)

    {frames, client} = receive_until_close(driver, client)
    assert [%{"reason" => "unknown_event", "event" => "dictation_start"}] = lines(frames)
    assert %{"t" => "companion_close", "channel" => 1} = frames |> List.last() |> elem(0)

    client = Driver.client_send(driver, client, "ping", %{}, 5)
    assert {[{%{"t" => "pong"}, <<>>}], _client} = Driver.client_receive(driver, client)
  end

  # The connection reads and writes in one process. Were the pump to wait for it
  # to read, and it for the pump to read, the channel would be dead.
  test "a page reaches the phone while the connection has not read what came before", ctx do
    {driver, client} = ready_phone!(ctx)
    client = open!(driver, client, 1, 2)

    {[%{"type" => "server_hello"}], client} =
      line!(driver, client, %{"type" => "client_hello", "protocol_version" => 8}, 3)

    children = DynamicSupervisor.which_children(ctx.tunnels)
    [connection] = for {_, pid, _, [Connection]} <- children, do: pid
    [pump] = for {_, pid, _, [CompanionPump]} <- children, do: pid
    socket = :sys.get_state(connection).socket
    :ok = :sys.suspend(connection)
    fields = %{"channel" => 1, "index" => 0, "last" => true}
    pull = %{"type" => "checklists_pull", "profile_id" => "main"}
    line = pull |> Map.put("pad", String.duplicate("pear", 10_000)) |> Jason.encode!()

    client =
      Enum.reduce(4..15, client, fn seq, client ->
        Driver.client_send(driver, client, "companion_line", fields, seq, line)
      end)

    # The session has handed on every line, and the pump has written them.
    Driver.release(driver, Driver.hold(driver))
    _written = :sys.get_state(pump)

    page = Jason.encode!(%{"type" => "checklists", "text" => String.duplicate("plum ", 8_000)})
    writing = Task.async(fn -> :gen_tcp.send(socket, [page, "\n"]) end)
    {frames, client} = Driver.client_receive(driver, client)
    assert [%{"type" => "checklists", "text" => "plum " <> _}] = lines(frames)
    assert Task.await(writing, 10_000) == :ok

    # What waited is all read in its order once the connection goes on.
    :ok = :sys.resume(connection)

    Enum.reduce(4..15, client, fn _seq, client ->
      {frames, client} = Driver.client_receive(driver, client)
      assert [%{"type" => "checklists", "lists" => []}] = lines(frames)
      client
    end)
  end

  # The pump waits for a connection only so long, and the phone hears why its
  # channel ended.
  test "a connection that reads nothing ends its channel with a reason, said once in the log",
       ctx do
    {:ok, _owner} =
      Registry.register(ctx.peers, @phone_id, %{session: self(), connected_since: @seen})

    opts = [
      device_id: @phone_id,
      channel: 1,
      registry: ctx.peers,
      endpoint: ctx.companion.endpoint,
      supervisor: ctx.tunnels,
      socket_dir: ctx.companion.socket_dir,
      kind: :phone,
      scope: :lists,
      session: self(),
      unread_ms: 20
    ]

    log =
      capture_log(fn ->
        {:ok, pump} = DynamicSupervisor.start_child(ctx.tunnels, {CompanionPump, opts})
        _connected = :sys.get_state(pump)
        children = DynamicSupervisor.which_children(ctx.tunnels)
        [connection] = for {_, pid, _, [Connection]} <- children, do: pid
        ended = Process.monitor(connection)
        :ok = :sys.suspend(connection)

        # Three times what may wait, in lines of a phone's size.
        line = String.duplicate("plum", 16_000)
        for _ <- 1..50, do: CompanionPump.line(pump, %{}, line)

        assert_receive {:mobile_event, %{"t" => "companion_close", "channel" => 1} = close}
        assert close["reason"] == "The chat did not keep up with what this phone sent."
        assert_receive {:desktop_family, :companion, {:pump_ended, 1, ^pump}}

        :ok = :sys.resume(connection)
        assert_receive {:DOWN, ^ended, :process, ^connection, _reason}
      end)

    assert [_before, _after] = String.split(log, "channel 1: its connection stopped reading")
  end

  test "a phone's turn says it draws trips once its channel pulled the trips index", ctx do
    {driver, client} = ready_phone!(ctx)
    client = send_msg(driver, client, "before-trips", 2)
    assert_receive {:routed, %{type: "msg"} = before}, 2_000
    refute Map.get(before, :draws_trips)

    client = open!(driver, client, 1, 3)

    {[%{"type" => "server_hello"}], client} =
      line!(driver, client, %{"type" => "client_hello", "protocol_version" => 8}, 4)

    {[%{"type" => "trips"}], client} =
      line!(driver, client, %{"type" => "trips_pull", "profile_id" => "main"}, 5)

    _client = send_msg(driver, client, "after-trips", 6)
    assert_receive {:routed, %{type: "msg", draws_trips: true} = routed}, 2_000
    refute Map.get(routed, :draws_lists)
  end

  # -- the phone's session ------------------------------------------------------------

  # A home's first Code connection makes this computer's store. The test makes
  # that one itself, so a phone's hello waits for its own answer alone.
  defp code_ready!(ctx) do
    identity = %{
      device: "first",
      client: :desktop,
      role: :primary,
      owner: "main",
      caller: :independent
    }

    opts = Keyword.put(ctx.companion.coding_opts, :epoch, 4)
    assert {:ok, _scope, %{targets: [_this_computer]}} = CodeService.open(identity, opts)
  end

  defp open!(driver, client, channel, seq) do
    Driver.client_send(driver, client, "companion_open", %{"channel" => channel}, seq)
  end

  # One line to the channel, and the lines it answers with.
  defp line!(driver, client, line, seq) do
    fields = %{"channel" => 1, "index" => 0, "last" => true}

    client =
      Driver.client_send(driver, client, "companion_line", fields, seq, Jason.encode!(line))

    {frames, client} = Driver.client_receive(driver, client)
    {lines(frames), client}
  end

  defp lines(frames) do
    for {%{"t" => "companion_line"}, bytes} <- frames, do: Jason.decode!(bytes)
  end

  defp receive_until_close(driver, client, seen \\ []) when length(seen) < 10 do
    {frames, client} = Driver.client_receive(driver, client)
    seen = seen ++ frames

    if Enum.any?(frames, fn {header, _bytes} -> header["t"] == "companion_close" end),
      do: {seen, client},
      else: receive_until_close(driver, client, seen)
  end

  defp send_msg(driver, client, id, seq) do
    msg = %{
      "client_msg_id" => id,
      "profile_id" => "main",
      "text" => "what's on my list?",
      "attach_ids" => []
    }

    Driver.client_send(driver, client, "msg", msg, seq)
  end

  defp ready_phone!(ctx) do
    {driver, client, _ack} = ready_phone_with_ack!(ctx, [])
    {driver, client}
  end

  defp ready_phone_with_ack!(ctx, opts) do
    test_pid = self()
    keys = %{ctx.phone.public => @phone_id}

    session_opts =
      [
        peer: {127, 0, 0, 1},
        gateway_keypair: ctx.gateway,
        primary_epoch: 4,
        device_store: :store,
        device_registry: ctx.registry,
        desktop_peers: ctx.peers,
        desktop_peer_supervisor: ctx.peer_supervisor,
        phone_families: %{
          companion:
            {Companion,
             kind: :phone,
             endpoint: ctx.companion.endpoint,
             supervisor: ctx.tunnels,
             socket_dir: ctx.companion.socket_dir}
        },
        find_device: fn :store, key -> {:ok, row(Map.fetch!(keys, key))} end,
        update_device: fn :store, id, %{last_seen: _seen} -> {:ok, row(id)} end,
        wall_clock: fn -> @seen end,
        hello_ack_builder: fn _state -> {:ok, hello_ack()} end,
        pending_approvals: fn "main" -> [] end,
        history_head: fn "main" -> {:ok, 0} end,
        read_frontier: fn "main" -> {:ok, 0} end,
        discover: fn -> {:ok, []} end,
        iroh_candidate: fn -> :none end,
        call_caps: fn _device ->
          %{"available" => true, "min_version" => 2, "max_version" => 3, "camera" => false}
        end,
        # A phone's msg is reported to the test; everything else is routed.
        event_router: fn
          %{type: "msg"} = event, _context, _opts ->
            send(test_pid, {:routed, event})
            :ok

          event, context, router_opts ->
            EventRouter.route(event, context, router_opts)
        end,
        run_request: &Task.start(&1)
      ]
      |> Keyword.merge(opts)
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)

    driver = Driver.start!(session_opts)

    {:ok, client} =
      Noise.initialize(:initiator, :ik,
        static_keypair: ctx.phone,
        remote_static: ctx.gateway.public
      )

    client = Driver.handshake!(driver, client)

    hello = %{
      "device_id" => @phone_id,
      "app_version" => "0.18.0",
      "last_server_seq" => 0,
      "protocol_v" => Protocol.protocol_version()
    }

    hello = Map.merge(hello, Keyword.get(opts, :test_hello_fields, %{}))
    client = Driver.client_send(driver, client, "hello", hello, 1)
    assert {[{%{"t" => "hello_ack"} = ack, <<>>}], client} = Driver.client_receive(driver, client)
    {driver, client, ack}
  end

  defp row(id), do: %{device_id: id, name: "Garden phone", kind: :phone}

  defp hello_ack do
    {min_version, max_version} = Protocol.supported_version_range()

    %{
      "session_id" => "phone-session",
      "min_version" => min_version,
      "max_version" => max_version,
      "profiles" => [%{"id" => "main", "name" => "Fermix"}],
      "candidates" => [],
      "history_head_seq" => 0,
      "read_up_to_seq" => 0,
      "caps" => %{"commands" => [], "max_media_bytes" => 20_971_520, "lists" => true},
      "primary_epoch" => 4
    }
  end

  # -- the primary's companion socket and lists ----------------------------------------

  defp groceries!(ctx) do
    {:ok, _answer} =
      ChecklistRegistry.edit(
        %{
          "changes" => [
            %{
              "list" => "Groceries",
              "ops" => [%{"op" => "create"}, %{"op" => "add", "text" => "Lemons"}]
            }
          ]
        },
        @owner_turn,
        ctx.companion.checklist_opts
      )

    {:ok, [list]} = ChecklistRegistry.device_index(:independent, ctx.companion.checklist_opts)
    list.id
  end

  # Two days the model planned; every title, stop and place here is invented.
  defp varonne!(ctx) do
    {:ok, _answer} =
      TripRegistry.edit(
        %{
          "trip" => "Varonne weekend",
          "ops" => [
            %{"op" => "create", "starts_on" => "2031-07-05", "days" => 2},
            %{"op" => "add", "text" => "Torre de Vale Escuro", "day" => 1, "time" => "10:00"},
            %{"op" => "add", "text" => "Boat to the lighthouse", "day" => 2, "time" => "11:30"}
          ]
        },
        @owner_turn,
        ctx.companion.trip_opts
      )

    {:ok, [trip]} = TripRegistry.device_index(:independent, ctx.companion.trip_opts)
    trip.id
  end

  defp primary_companion!(suffix) do
    # A short root, as DesktopRailHelper.root!/1's: the channel's tunnel socket under
    # it must fit a socket address on macOS (103 bytes under its deep tmp folder).
    dir = Path.join(System.tmp_dir!(), "plists-#{suffix}")
    FermixTestSupport.SafeRm.mark!(dir)
    repo = :"phone_lists_repo_#{suffix}"
    registry = :"phone_lists_registry_#{suffix}"
    connections = :"phone_lists_conns_#{suffix}"
    endpoint = :"phone_lists_endpoint_#{suffix}"
    socket_path = Path.join(System.tmp_dir!(), "fermix-plists-#{suffix}.sock")
    socket_dir = Path.join(dir, "mobile")
    File.mkdir_p!(socket_dir)
    File.chmod!(socket_dir, 0o700)

    on_exit(fn ->
      FermixTestSupport.SafeRm.rm_rf!(dir)
      FermixTestSupport.SafeRm.rm(socket_path)
    end)

    start_supervised!(
      {Repo,
       name: repo,
       enabled: true,
       coding_store: FermixTestSupport.CodingStore.start!(),
       database_path: Path.join(dir, "memory.db")}
    )

    start_supervised!({Registry, keys: :duplicate, name: registry}, id: registry)

    approvals =
      start_supervised!(
        {Approvals,
         name: nil,
         schedule: fn _message, _delay -> make_ref() end,
         announce: fn _profile, _card, _transport -> :ok end}
      )

    start_supervised!(
      Supervisor.child_spec({DynamicSupervisor, name: connections, strategy: :one_for_one},
        id: connections
      )
    )

    checklist_opts = [repo: repo, notifier: &ChecklistNotifier.changed(&1, registry)]

    coding_opts = [
      repo: repo,
      registry: registry,
      computer_name: "Garden VM",
      always_on?: true,
      enabled?: fn -> true end,
      passive: fn vendor, _ -> %{vendor: vendor, state: :missing, ready: false} end
    ]

    start_supervised!(
      {Endpoint,
       name: endpoint,
       socket_path: socket_path,
       connection_supervisor: connections,
       connection_opts: [
         registry: registry,
         approvals: approvals,
         checklist_opts: checklist_opts,
         trip_opts: checklist_opts,
         dictation_opts: [stream: [backend: Hears]],
         request_opts: [engine_role: %{role: :primary, primary: nil}],
         move_in_progress: fn -> :none end,
         coding: coding_opts,
         primary_epoch: fn -> {:ok, 4} end,
         status_watch: nil
       ]},
      id: endpoint
    )

    %{
      endpoint: endpoint,
      socket_dir: socket_dir,
      checklist_opts: checklist_opts,
      trip_opts: checklist_opts,
      coding_opts: coding_opts
    }
  end
end
