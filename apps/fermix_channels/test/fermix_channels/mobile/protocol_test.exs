defmodule FermixChannels.Mobile.ProtocolTest do
  use ExUnit.Case, async: true

  alias FermixChannels.Mobile.Protocol

  # Protocol 2 as it shipped, then what M75, M87 and M97 added to it (additive,
  # still 2).
  @client_events ~w(
    hello msg attach_begin attach_chunk attach_end command cancel history_pull media_fetch
    push_register push_unregister ack read_state request_status pair_request unpair ping
    companion_open companion_line companion_close manage loopback_request loopback_failed
    snapshot_stored snapshot_refused enroll_request move_offer move_chunk move_end
    move_commit move_resume call_open call_line call_audio call_frame call_close
    offers link_path join_request
    invoke_open invoke_part invoke_cancel invoke_result invoke_status invoke_restarted
    push_subscribe
  )
  @server_events ~w(
    hello_ack accepted attach_status turn_started text_delta tool_event text_done turn_done
    media_begin media_chunk media_end turn_error row reaction approval approval_resolved
    link_preview read_state history_page request_status_page notice pair_approved pair_denied
    error pong event_part
    companion_line companion_close manage_result loopback_open loopback_response
    loopback_close snapshot_begin snapshot_chunk snapshot_end enroll_accepted move_accept
    move_ready move_done call_attached call_line call_audio call_close
    join_approved join_denied
    invoke_open invoke_part invoke_cancel invoke_result invoke_status
  )

  # Protocol 1 never had a client, so protocol 2's window was itself alone
  # (M51 D1); from protocol 3 on the window is N/N-1.
  test "publishes the protocol 3 window and approved event catalogs" do
    assert Protocol.protocol_version() == 3
    assert Protocol.supported_version_range() == {2, 3}
    assert Protocol.client_events() == @client_events
    assert Protocol.server_events() == @server_events
    assert Protocol.max_header_bytes() == 4_096
    assert Protocol.max_raw_chunk_bytes() == 61_440
    assert Protocol.max_plaintext_bytes() == 65_519
    assert Protocol.max_event_bytes() == 1_048_576
  end

  test "negotiates supported, old, and new clients directionally" do
    assert :ok = Protocol.negotiate(2)
    assert :ok = Protocol.negotiate(3)
    assert {:error, :client_too_old} = Protocol.negotiate(1)
    assert {:error, :client_too_new} = Protocol.negotiate(4)
  end

  # M97 §3.4: the hello's window runs both ways, as the companion's does. A
  # hello names the newest version its sender speaks (`protocol_v`) and may
  # name the oldest (`min_protocol_v`); one that names none speaks its own
  # alone. The answer is the versions both windows hold, the newest of which
  # the session is served.
  test "negotiates a hello's window against a server's, both ways" do
    window = Protocol.supported_version_range()

    assert {:ok, {2, 3}} = Protocol.negotiate_hello(3, 2, window)
    assert {:ok, {2, 2}} = Protocol.negotiate_hello(2, nil, window)
    assert {:ok, {3, 3}} = Protocol.negotiate_hello(3, nil, window)
    assert {:ok, {3, 3}} = Protocol.negotiate_hello(4, 3, window)
    assert {:ok, {2, 2}} = Protocol.negotiate_hello(2, 1, window)
    assert {:ok, {3, 3}} = Protocol.negotiate_hello(3, 2, {3, 4})
    assert {:error, :client_too_new} = Protocol.negotiate_hello(4, nil, window)
    assert {:error, :client_too_new} = Protocol.negotiate_hello(5, 4, window)
    assert {:error, :client_too_old} = Protocol.negotiate_hello(1, nil, window)
    assert {:error, :client_too_old} = Protocol.negotiate_hello(3, 2, {4, 5})
  end

  test "a hello above the window decodes when the oldest it names is one the window holds" do
    fields = %{"device_id" => "device-1", "app_version" => "1.0.0", "last_server_seq" => 0}

    hello = fn version, extra ->
      fields = fields |> Map.put("protocol_v", version) |> Map.merge(extra)
      Protocol.decode_client_frame(client_frame("hello", 1, fields, <<>>, version))
    end

    assert {:ok, %{type: "hello", version: 4, payload: %{"min_protocol_v" => 3}}} =
             hello.(4, %{"min_protocol_v" => 3})

    assert {:ok, %{type: "hello", version: 3}} = hello.(3, %{"min_protocol_v" => 2})
    assert {:ok, %{type: "hello", version: 2}} = hello.(2, %{})

    assert {:error, {:unsupported_protocol_version, :client_too_new, 4}} = hello.(4, %{})

    assert {:error, {:unsupported_protocol_version, :client_too_new, 5}} =
             hello.(5, %{"min_protocol_v" => 4})

    assert {:error, {:unsupported_protocol_version, :client_too_old, 1}} =
             hello.(1, %{"min_protocol_v" => 1})

    # The oldest is a version no newer than the hello's own (the encoder
    # refuses any null field before it reads one).
    assert {:error, {:invalid_field, "min_protocol_v"}} = hello.(3, %{"min_protocol_v" => nil})

    for bad <- [0, -1, "2", 2.5, 4] do
      assert {:error, {:invalid_field, "min_protocol_v"}} = hello.(3, %{"min_protocol_v" => bad}),
             inspect(bad)

      assert {:error, {:invalid_field, "min_protocol_v"}} =
               Protocol.encode_client_frame(
                 "hello",
                 Map.merge(fields, %{"protocol_v" => 3, "min_protocol_v" => bad}),
                 1,
                 <<>>,
                 version: 3
               ),
             inspect(bad)
    end

    # Only a hello names a window: any other frame above it is too new.
    assert {:error, {:unsupported_protocol_version, :client_too_new, 4}} =
             Protocol.decode_client_frame(
               client_frame("ping", 1, %{"min_protocol_v" => 3}, <<>>, 4)
             )
  end

  test "an out-of-window envelope names the direction and the client's version" do
    assert {:error, {:unsupported_protocol_version, :client_too_new, 4}} =
             Protocol.decode_client_frame(
               encode_frame(%{"v" => 4, "t" => "ping", "seq" => 1}, "")
             )

    assert {:error, {:unsupported_protocol_version, :client_too_old, 1}} =
             Protocol.decode_client_frame(
               encode_frame(%{"v" => 1, "t" => "ping", "seq" => 1}, "")
             )
  end

  test "event_part is server-only: a client-sent part is refused like any unknown event" do
    frame = client_frame("event_part", 1, %{"index" => 0, "count" => 2}, "{}")
    assert {:error, {:unknown_event, "event_part"}} = Protocol.decode_client_frame(frame)
  end

  test "an event within the header cap stays one frame" do
    assert {:ok, [frame]} = Protocol.encode_server_event("pong", %{}, 3, <<>>, [])
    assert {:ok, ^frame} = Protocol.encode_server_frame("pong", %{}, 3)
  end

  test "a header over 4 KiB travels as a contiguous event_part run that reassembles" do
    payload = %{"turn_id" => "turn-1", "server_seq" => 9, "text" => String.duplicate("a", 5_000)}

    assert {:ok, frames} = Protocol.encode_server_event("text_done", payload, 5, <<>>, version: 2)
    assert length(frames) == 2

    assert Enum.map(frames, &decode_frame!(&1).header) == [
             %{"v" => 2, "t" => "event_part", "seq" => 5, "index" => 0, "count" => 2},
             %{"v" => 2, "t" => "event_part", "seq" => 6, "index" => 1, "count" => 2}
           ]

    assert reassemble(frames) == Map.put(payload, "t", "text_done")
  end

  test "a 64 KiB reply splits into parts that each fit one Noise message" do
    payload = %{"turn_id" => "turn-1", "server_seq" => 9, "text" => String.duplicate("é", 32_768)}

    assert {:ok, frames} = Protocol.encode_server_event("text_done", payload, 1, <<>>, [])
    assert length(frames) == 2
    assert Enum.all?(frames, &(byte_size(&1) <= Protocol.max_plaintext_bytes()))
    assert Enum.all?(frames, &(byte_size(decode_frame!(&1).bytes) <= 61_440))
    assert reassemble(frames) == Map.put(payload, "t", "text_done")
  end

  test "a reply past the 1 MiB event cap is cut on a UTF-8 boundary and marked truncated" do
    # Two-byte characters and escaped newlines: the cut has to respect both the
    # codepoint boundary and the JSON escaping that lengthens the header.
    text = String.duplicate("é\n", 400_000)
    payload = %{"turn_id" => "turn-1", "server_seq" => 9, "text" => text}

    assert {:ok, frames} = Protocol.encode_server_event("text_done", payload, 1, <<>>, [])
    json = frames |> Enum.map(&decode_frame!(&1).bytes) |> IO.iodata_to_binary()
    assert byte_size(json) <= Protocol.max_event_bytes()

    event = Jason.decode!(json)
    assert event["truncated"] == true
    assert String.valid?(event["text"])
    assert String.starts_with?(text, event["text"])
    assert byte_size(event["text"]) > 600_000
  end

  test "a single history row past the event cap ships truncated; the page shape stays" do
    row = %{
      "server_seq" => 4,
      "role" => "assistant",
      "content" => String.duplicate("x", 1_100_000),
      "ts" => "2026-09-27T12:00:00Z",
      "media_refs" => []
    }

    payload = %{
      "profile_id" => "main",
      "messages" => [row],
      "next_after_seq" => 4,
      "history_head_seq" => 4
    }

    assert {:ok, frames} = Protocol.encode_server_event("history_page", payload, 1, <<>>, [])
    event = reassemble(frames)
    assert byte_size(Jason.encode!(event)) <= Protocol.max_event_bytes()
    assert [%{"truncated" => true, "content" => content, "server_seq" => 4}] = event["messages"]
    assert String.starts_with?(row["content"], content)
    assert event["next_after_seq"] == 4
  end

  test "a row announced past the event cap ships truncated, like the reply it carries" do
    payload = %{
      "profile_id" => "main",
      "server_seq" => 11,
      "role" => "assistant",
      "text" => String.duplicate("x", 1_100_000),
      "ts" => "2026-09-27T12:00:00Z",
      "media_refs" => []
    }

    assert {:ok, frames} = Protocol.encode_server_event("row", payload, 1, <<>>, [])
    event = reassemble(frames)
    assert byte_size(Jason.encode!(event)) <= Protocol.max_event_bytes()
    assert event["truncated"] == true
    assert event["server_seq"] == 11
    assert String.starts_with?(payload["text"], event["text"])
  end

  test "any other event past the 1 MiB cap is refused, never truncated" do
    payload = %{"kind" => "info", "text" => String.duplicate("x", 1_100_000)}

    assert {:error, {:event_too_large, size, 1_048_576}} =
             Protocol.encode_server_event("notice", payload, 1, <<>>, [])

    assert size > 1_048_576
  end

  test "event_part is a transport frame, not a logical event" do
    assert {:error, :nested_event_part} =
             Protocol.encode_server_event("event_part", %{"index" => 0, "count" => 2}, 1, "x", [])

    assert {:ok, _frame} =
             Protocol.encode_server_frame("event_part", %{"index" => 1, "count" => 2}, 1, "x")

    assert {:error, {:invalid_field, "index"}} =
             Protocol.encode_server_frame("event_part", %{"index" => 2, "count" => 2}, 1, "x")

    assert {:error, {:invalid_field, "count"}} =
             Protocol.encode_server_frame("event_part", %{"index" => 0, "count" => 1}, 1, "x")

    assert {:error, {:missing_field, "bytes"}} =
             Protocol.encode_server_frame("event_part", %{"index" => 0, "count" => 2}, 1)
  end

  test "decodes a valid hello and keeps additive fields" do
    frame =
      client_frame("hello", 1, %{
        "device_id" => "device-1",
        "app_version" => "1.0.0",
        "last_server_seq" => 0,
        "protocol_v" => 2,
        "future" => %{"ok" => true}
      })

    assert {:ok, event} = Protocol.decode_client_frame(frame)
    assert event.version == 2
    assert event.type == "hello"
    assert event.seq == 1
    assert event.bytes == <<>>
    assert event.payload["future"] == %{"ok" => true}
  end

  test "a hello's relay list revision is 16 lowercase hex digits, or absent" do
    hello = fn rev ->
      client_frame("hello", 1, %{
        "device_id" => "device-1",
        "app_version" => "1.0.0",
        "last_server_seq" => 0,
        "protocol_v" => 2,
        "relay_list_rev" => rev
      })
    end

    assert {:ok, %{payload: %{"relay_list_rev" => "0123456789abcdef"}}} =
             Protocol.decode_client_frame(hello.("0123456789abcdef"))

    for bad <- ["0123456789ABCDEF", "0123", 42] do
      assert {:error, {:invalid_field, "relay_list_rev"}} =
               Protocol.decode_client_frame(hello.(bad))
    end
  end

  # M75 D14: a phone tells the daemon the highest primary epoch it has seen,
  # and a phone that has seen none sends none.
  test "a hello may carry the highest primary epoch the phone has seen" do
    hello = fn fields ->
      client_frame(
        "hello",
        1,
        Map.merge(
          %{
            "device_id" => "device-1",
            "app_version" => "1.0.0",
            "last_server_seq" => 0,
            "protocol_v" => 2
          },
          fields
        )
      )
    end

    assert {:ok, %{payload: %{"primary_epoch" => 4}}} =
             Protocol.decode_client_frame(hello.(%{"primary_epoch" => 4}))

    assert {:ok, %{payload: payload}} = Protocol.decode_client_frame(hello.(%{}))
    refute Map.has_key?(payload, "primary_epoch")

    for bad <- [0, -1, "4", 4.0, 18_446_744_073_709_551_616] do
      assert {:error, {:invalid_field, "primary_epoch"}} =
               Protocol.decode_client_frame(hello.(%{"primary_epoch" => bad})),
             inspect(bad)
    end
  end

  # The daemon announces its own epoch on every hello_ack and pair_approved;
  # it never sends either without one.
  test "hello_ack and pair_approved carry the primary epoch the daemon is at" do
    ack = %{
      "session_id" => "s",
      "min_version" => 2,
      "max_version" => 3,
      "profiles" => [],
      "candidates" => [],
      "history_head_seq" => 0,
      "read_up_to_seq" => 0,
      "caps" => %{"commands" => [], "max_media_bytes" => 1},
      "primary_epoch" => 2
    }

    approved = %{
      "device_id" => "device-1",
      "candidates" => [],
      "profiles" => [%{"id" => "main", "name" => "Fermix"}],
      "push_salt" => Base.encode64(:binary.copy(<<7>>, 32)),
      "primary_epoch" => 2
    }

    for {type, payload} <- [{"hello_ack", ack}, {"pair_approved", approved}] do
      assert {:ok, frame} = Protocol.encode_server_frame(type, payload, 1)
      assert {:ok, %{header: %{"primary_epoch" => 2}}} = decode_frame(frame)

      assert {:error, {:missing_field, "primary_epoch"}} =
               Protocol.encode_server_frame(type, Map.delete(payload, "primary_epoch"), 1)

      for bad <- [0, -3, "2", 2.5] do
        assert {:error, {:invalid_field, "primary_epoch"}} =
                 Protocol.encode_server_frame(type, %{payload | "primary_epoch" => bad}, 1),
               "#{type} #{inspect(bad)}"
      end
    end
  end

  test "requires a positive u64 session sequence and matching protocol version" do
    fields = %{
      "device_id" => "device-1",
      "app_version" => "1.0.0",
      "last_server_seq" => 0,
      "protocol_v" => 2
    }

    assert {:error, :invalid_seq} = Protocol.decode_client_frame(client_frame("hello", 0, fields))

    assert {:error, :protocol_version_mismatch} =
             Protocol.decode_client_frame(client_frame("hello", 1, %{fields | "protocol_v" => 1}))

    too_large = 18_446_744_073_709_551_616

    assert {:error, :invalid_seq} =
             Protocol.decode_client_frame(client_frame("hello", too_large, fields))
  end

  test "validates message and history constraints" do
    assert {:ok, %{type: "msg"}} =
             Protocol.decode_client_frame(
               client_frame("msg", 2, %{
                 "client_msg_id" => "c-1",
                 "profile_id" => "main",
                 "text" => "hello",
                 "attach_ids" => []
               })
             )

    assert {:error, {:missing_field, "content"}} =
             Protocol.decode_client_frame(
               client_frame("msg", 2, %{
                 "client_msg_id" => "c-1",
                 "profile_id" => "main",
                 "text" => "",
                 "attach_ids" => []
               })
             )

    assert {:error, {:invalid_field, "limit"}} =
             Protocol.decode_client_frame(
               client_frame("history_pull", 3, %{
                 "profile_id" => "main",
                 "after_seq" => 0,
                 "limit" => 201
               })
             )
  end

  # Mobile protocol 2: a pull pages forward from `after_seq` or backward from
  # `before_seq`, never both, and a page always carries both of its cursors.
  test "a history pull takes exactly one cursor, and a page carries its cursors" do
    pull = %{"profile_id" => "main", "limit" => 50}

    assert {:ok, %{payload: %{"before_seq" => 9}}} =
             Protocol.decode_client_frame(
               client_frame("history_pull", 1, Map.put(pull, "before_seq", 9))
             )

    assert {:error, {:invalid_field, "before_seq"}} =
             Protocol.decode_client_frame(
               client_frame(
                 "history_pull",
                 1,
                 Map.merge(pull, %{"after_seq" => 0, "before_seq" => 9})
               )
             )

    assert {:error, {:invalid_field, "before_seq"}} =
             Protocol.decode_client_frame(
               client_frame("history_pull", 1, Map.put(pull, "before_seq", 0))
             )

    assert {:error, {:missing_field, "after_seq"}} =
             Protocol.decode_client_frame(client_frame("history_pull", 1, pull))

    page = %{
      "profile_id" => "main",
      "messages" => [],
      "next_after_seq" => 8,
      "history_head_seq" => 12,
      "prev_before_seq" => 3
    }

    assert {:ok, _frame} = Protocol.encode_server_frame("history_page", page, 1)

    for field <- ~w(next_after_seq history_head_seq) do
      assert {:error, {:missing_field, ^field}} =
               Protocol.encode_server_frame("history_page", Map.delete(page, field), 1)
    end

    assert {:error, {:invalid_field, "prev_before_seq"}} =
             Protocol.encode_server_frame("history_page", %{page | "prev_before_seq" => 0}, 1)
  end

  test "attach_begin carries the hash required for pre-transfer dedup" do
    hash = String.duplicate("a", 64)

    assert {:ok, %{type: "attach_begin", payload: %{"sha256" => ^hash}}} =
             Protocol.decode_client_frame(
               client_frame("attach_begin", 4, %{
                 "attach_id" => "a-1",
                 "kind" => "image",
                 "mime" => "image/jpeg",
                 "size_bytes" => 100,
                 "sha256" => hash
               })
             )

    assert {:error, {:invalid_field, "sha256"}} =
             Protocol.decode_client_frame(
               client_frame("attach_begin", 4, %{
                 "attach_id" => "a-1",
                 "kind" => "image",
                 "mime" => "image/jpeg",
                 "size_bytes" => 100,
                 "sha256" => "bad"
               })
             )
  end

  test "attach_begin takes an optional poster_of naming the video a still belongs to (M67)" do
    begin = %{
      "attach_id" => "a-2",
      "kind" => "image",
      "mime" => "image/jpeg",
      "size_bytes" => 100,
      "sha256" => String.duplicate("b", 64)
    }

    assert {:ok, %{payload: %{"poster_of" => "a-1"}}} =
             Protocol.decode_client_frame(
               client_frame("attach_begin", 4, Map.put(begin, "poster_of", "a-1"))
             )

    assert {:error, {:invalid_field, "poster_of"}} =
             Protocol.decode_client_frame(
               client_frame("attach_begin", 4, Map.put(begin, "poster_of", ""))
             )
  end

  test "only chunk events accept raw bytes and enforce the 60 KiB cap" do
    bytes = :binary.copy(<<7>>, Protocol.max_raw_chunk_bytes())

    assert {:ok, %{type: "attach_chunk", bytes: ^bytes}} =
             Protocol.decode_client_frame(
               client_frame("attach_chunk", 5, %{"attach_id" => "a-1", "index" => 0}, bytes)
             )

    assert {:error, {:raw_chunk_too_large, 61_441, 61_440}} =
             Protocol.decode_client_frame(
               client_frame(
                 "attach_chunk",
                 5,
                 %{"attach_id" => "a-1", "index" => 0},
                 bytes <> <<0>>
               )
             )

    assert {:error, {:unexpected_binary, "ping"}} =
             Protocol.decode_client_frame(client_frame("ping", 6, %{}, <<1>>))
  end

  test "deterministic chunk corpus round-trips arbitrary binary tails" do
    for size <- [1, 2, 15, 16, 255, 1_024, 8_191, 32_768, 61_440] do
      bytes = for offset <- 0..(size - 1), into: <<>>, do: <<rem(offset * 131 + size, 256)>>
      frame = client_frame("attach_chunk", 5, %{"attach_id" => "a-1", "index" => 0}, bytes)
      assert {:ok, %{bytes: ^bytes}} = Protocol.decode_client_frame(frame)
    end
  end

  # The phone's secure-hardware attestation rides as the pair_request's raw
  # tail; its shape is checked, not its certificates (M51 D3).
  test "a pair_request carries its platform and an attestation chain as its raw tail" do
    chain = "leafcertintermediateroot"
    fields = pair_request_fields([8, 12, 4])

    assert {:ok, %{type: "pair_request", bytes: ^chain, payload: %{"platform" => "android"}}} =
             Protocol.decode_client_frame(client_frame("pair_request", 1, fields, chain))

    assert {:error, {:missing_field, "bytes"}} =
             Protocol.decode_client_frame(client_frame("pair_request", 1, fields))

    assert {:error, {:invalid_field, "attestation.cert_lengths"}} =
             Protocol.decode_client_frame(client_frame("pair_request", 1, fields, chain <> "x"))

    for field <- ~w(platform attestation) do
      assert {:error, {:missing_field, ^field}} =
               Protocol.decode_client_frame(
                 client_frame("pair_request", 1, Map.delete(fields, field), chain)
               )
    end

    assert {:error, {:invalid_field, "platform"}} =
             Protocol.decode_client_frame(
               client_frame("pair_request", 1, %{fields | "platform" => "windows"}, chain)
             )
  end

  test "an attestation is bounded as the phone bounds it" do
    valid = %{"kind" => "android_keymint", "cert_lengths" => [1]}

    for {attestation, field} <- [
          {%{valid | "kind" => "tpm"}, "attestation.kind"},
          {%{valid | "cert_lengths" => []}, "attestation.cert_lengths"},
          {%{valid | "cert_lengths" => List.duplicate(1, 7)}, "attestation.cert_lengths"},
          {%{valid | "cert_lengths" => [0]}, "attestation.cert_lengths"},
          {%{valid | "cert_lengths" => ["1"]}, "attestation.cert_lengths"},
          {Map.delete(valid, "kind"), "attestation"},
          {"android_keymint", "attestation"}
        ] do
      fields = Map.put(pair_request_fields([1]), "attestation", attestation)

      assert {:error, {:invalid_field, ^field}} =
               Protocol.decode_client_frame(client_frame("pair_request", 1, fields, "x"))
    end

    long = :binary.copy("x", 16_385)
    fields = pair_request_fields([8_000, 8_385])

    assert {:error, {:attestation_chain_too_large, 16_385, 16_384}} =
             Protocol.decode_client_frame(client_frame("pair_request", 1, fields, long))

    longest = binary_part(long, 0, 16_384)
    fields = pair_request_fields([8_000, 8_384])

    assert {:ok, _event} =
             Protocol.decode_client_frame(client_frame("pair_request", 1, fields, longest))
  end

  # M19 §7.4: each kind of proof has its own shape. An iPhone names the id of
  # its App Attest key and sends one CBOR attestation object as the tail; an
  # Android phone names its certificates' lengths. Neither carries the other's
  # field.
  test "an iPhone's pair_request carries its key id and one attestation object" do
    key_id = Base.encode64(:binary.copy(<<7>>, 32))
    object = :binary.copy("o", 5_500)

    fields =
      pair_request_fields([1])
      |> Map.put("platform", "ios")
      |> Map.put("attestation", %{"kind" => "apple_app_attest", "key_id" => key_id})

    assert {:ok,
            %{
              type: "pair_request",
              bytes: ^object,
              payload: %{"platform" => "ios", "attestation" => %{"key_id" => ^key_id}}
            }} = Protocol.decode_client_frame(client_frame("pair_request", 1, fields, object))

    assert {:error, {:missing_field, "bytes"}} =
             Protocol.decode_client_frame(client_frame("pair_request", 1, fields))

    longest = :binary.copy("o", 16_384)

    assert {:ok, _event} =
             Protocol.decode_client_frame(client_frame("pair_request", 1, fields, longest))

    assert {:error, {:attestation_chain_too_large, 16_385, 16_384}} =
             Protocol.decode_client_frame(client_frame("pair_request", 1, fields, longest <> "o"))
  end

  test "each kind of attestation refuses the other kind's field" do
    key_id = Base.encode64(:binary.copy(<<7>>, 32))
    apple = %{"kind" => "apple_app_attest", "key_id" => key_id}
    android = %{"kind" => "android_keymint", "cert_lengths" => [1]}

    for {attestation, field} <- [
          {Map.put(apple, "cert_lengths", [1]), "attestation.cert_lengths"},
          {Map.delete(apple, "key_id"), "attestation"},
          {%{apple | "key_id" => Base.encode64(:binary.copy(<<7>>, 31))}, "attestation.key_id"},
          {%{apple | "key_id" => Base.encode64(:binary.copy(<<7>>, 33))}, "attestation.key_id"},
          {%{apple | "key_id" => "not base64!"}, "attestation.key_id"},
          {%{apple | "key_id" => 7}, "attestation.key_id"},
          {Map.put(android, "key_id", key_id), "attestation.key_id"},
          {Map.delete(android, "cert_lengths"), "attestation"}
        ] do
      fields = Map.put(pair_request_fields([1]), "attestation", attestation)

      assert {:error, {:invalid_field, ^field}} =
               Protocol.decode_client_frame(client_frame("pair_request", 1, fields, "x")),
             inspect(attestation)
    end
  end

  # M19 §7.4: an iPhone's session proof rides in its hello, base64, at most
  # 512 characters. The frame bounds it; the session verifies it.
  test "a hello may carry an App Attest assertion, bounded" do
    hello = %{
      "device_id" => "device-1",
      "app_version" => "1.0",
      "last_server_seq" => 0,
      "protocol_v" => 2
    }

    assertion = Base.encode64(:binary.copy(<<1>>, 150))
    longest = Base.encode64(:binary.copy(<<1>>, 384))
    assert byte_size(longest) == Protocol.max_attest_assertion_chars()

    for value <- [assertion, longest] do
      assert {:ok, %{payload: %{"attest_assertion" => ^value}}} =
               Protocol.decode_client_frame(
                 client_frame("hello", 1, Map.put(hello, "attest_assertion", value))
               )
    end

    assert {:ok, %{payload: payload}} =
             Protocol.decode_client_frame(client_frame("hello", 1, hello))

    refute is_map_key(payload, "attest_assertion")

    for value <- ["", "not base64!", 7, nil, Base.encode64(:binary.copy(<<1>>, 385))] do
      assert {:error, {:invalid_field, "attest_assertion"}} =
               Protocol.decode_client_frame(
                 client_frame("hello", 1, Map.put(hello, "attest_assertion", value))
               ),
             inspect(value)
    end
  end

  test "pair_approved gives the phone its 32-byte push salt" do
    approved = %{
      "device_id" => "device-1",
      "candidates" => [],
      "profiles" => [%{"id" => "main", "name" => "Fermix"}],
      "push_salt" => Base.encode64(:binary.copy(<<7>>, 32)),
      "push" => ["apns"],
      "primary_epoch" => 3
    }

    assert {:ok, _frame} = Protocol.encode_server_frame("pair_approved", approved, 1)

    assert {:error, {:missing_field, "push_salt"}} =
             Protocol.encode_server_frame("pair_approved", Map.delete(approved, "push_salt"), 1)

    for salt <- [Base.encode64(:binary.copy(<<7>>, 31)), "not base64!", 32] do
      assert {:error, {:invalid_field, "push_salt"}} =
               Protocol.encode_server_frame("pair_approved", %{approved | "push_salt" => salt}, 1)
    end
  end

  # The daemon pushes through APNs and, from protocol 3, through Fermix's
  # push relay (`fcm`, M99 §14): the codec sends no other service, and no
  # service twice, in either list, and `fcm` never at protocol 2.
  test "pair_approved and hello_ack name the push services this daemon has" do
    approved = %{
      "device_id" => "device-1",
      "candidates" => [],
      "profiles" => [%{"id" => "main", "name" => "Fermix"}],
      "push_salt" => Base.encode64(:binary.copy(<<7>>, 32)),
      "push" => ["apns"],
      "primary_epoch" => 3
    }

    for push <- [[], ["apns"], ["fcm"], ["apns", "fcm"]] do
      assert {:ok, _frame} =
               Protocol.encode_server_frame("pair_approved", %{approved | "push" => push}, 1)
    end

    # Protocol 2 shipped pair_approved without the list (engine 0.16.0), so
    # an approval that has none is still one.
    assert {:ok, _frame} =
             Protocol.encode_server_frame("pair_approved", Map.delete(approved, "push"), 1)

    for push <- [["gcm"], ["webpush"], ["apns", "apns"], ["fcm", "fcm"], "apns"] do
      assert {:error, {:invalid_field, "push"}} =
               Protocol.encode_server_frame("pair_approved", %{approved | "push" => push}, 1)
    end

    for push <- [["fcm"], ["apns", "fcm"]] do
      assert {:error, {:invalid_field, "push"}} =
               Protocol.encode_server_frame(
                 "pair_approved",
                 %{approved | "push" => push},
                 1,
                 <<>>,
                 version: 2
               )
    end

    ack = %{
      "session_id" => "s",
      "min_version" => 2,
      "max_version" => 3,
      "profiles" => [],
      "candidates" => [],
      "history_head_seq" => 0,
      "read_up_to_seq" => 0,
      "caps" => %{"commands" => [], "max_media_bytes" => 1, "push" => ["apns"]},
      "primary_epoch" => 3
    }

    assert {:ok, _frame} = Protocol.encode_server_frame("hello_ack", ack, 1)

    for push <- [["gcm"], ["web"], ["apns", "apns"]] do
      assert {:error, {:invalid_field, "caps.push"}} =
               Protocol.encode_server_frame("hello_ack", put_in(ack, ["caps", "push"], push), 1)
    end
  end

  # M87: whether this primary serves a call from the phone, why not, and the
  # Realtime versions a call needs. Absent from an older primary, and from a
  # desktop's hello_ack.
  test "hello_ack's caps.call says whether calls are served, and why not" do
    ack = %{
      "session_id" => "s",
      "min_version" => 2,
      "max_version" => 3,
      "profiles" => [],
      "candidates" => [],
      "history_head_seq" => 0,
      "read_up_to_seq" => 0,
      "caps" => %{"commands" => [], "max_media_bytes" => 1},
      "primary_epoch" => 3
    }

    served = %{"available" => true, "min_version" => 2, "max_version" => 3, "camera" => false}
    assert {:ok, _frame} = Protocol.encode_server_frame("hello_ack", ack, 1)

    assert {:ok, _frame} =
             Protocol.encode_server_frame("hello_ack", put_in(ack, ["caps", "call"], served), 1)

    # A string: a later primary's reason reads as one this app is too old for.
    for reason <- ~w(voice_off no_key engine_not_for_phones busy) do
      refused = served |> Map.put("available", false) |> Map.put("reason", reason)

      assert {:ok, _frame} =
               Protocol.encode_server_frame(
                 "hello_ack",
                 put_in(ack, ["caps", "call"], refused),
                 1
               )
    end

    for bad <- [
          Map.put(served, "reason", "voice_off"),
          %{served | "available" => false},
          served |> Map.put("available", false) |> Map.put("reason", ""),
          served |> Map.put("available", false) |> Map.put("reason", 7),
          Map.delete(served, "min_version"),
          %{served | "max_version" => 0},
          %{served | "camera" => "no"},
          "yes"
        ] do
      assert {:error, {:invalid_field, "caps.call"}} =
               Protocol.encode_server_frame("hello_ack", put_in(ack, ["caps", "call"], bad), 1)
    end
  end

  # Protocol 2 shipped push_register as {apns_token, environment} (engine
  # 0.16.0), and one protocol number keeps one shape of an event, so the
  # {platform, token, environment?} shape it had on dev for a while is refused
  # like any other malformed push_register.
  test "push_register is the APNs token and environment protocol 2 shipped with" do
    fields = %{"apns_token" => "0123456789abcdef", "environment" => "development"}

    assert {:ok, %{type: "push_register", payload: ^fields}} =
             Protocol.decode_client_frame(client_frame("push_register", 1, fields))

    refused = [
      {%{"environment" => "production"}, {:missing_field, "apns_token"}},
      {%{"apns_token" => "abc123"}, {:missing_field, "environment"}},
      {%{"apns_token" => "", "environment" => "production"}, {:invalid_field, "apns_token"}},
      {%{"apns_token" => "abc123", "environment" => "staging"}, {:invalid_field, "environment"}},
      {%{"platform" => "ios", "token" => "abc123", "environment" => "production"},
       {:missing_field, "apns_token"}},
      {%{"platform" => "android", "token" => "fcm-token"}, {:missing_field, "apns_token"}}
    ]

    for {fields, reason} <- refused do
      assert {:error, ^reason} =
               Protocol.decode_client_frame(client_frame("push_register", 1, fields)),
             inspect(fields)
    end
  end

  test "push_unregister carries nothing" do
    assert {:ok, %{type: "push_unregister", payload: %{}}} =
             Protocol.decode_client_frame(client_frame("push_unregister", 1, %{}))
  end

  # M99 §14: a phone's push subscription, at protocol 3 only.
  test "push_subscribe is the service, the address and the phone's two keys, from protocol 3" do
    assert Protocol.relay_push_version() == 3
    fields = push_subscription()

    assert {:ok, %{type: "push_subscribe", version: 3, payload: ^fields}} =
             Protocol.decode_client_frame(client_frame("push_subscribe", 1, fields, <<>>, 3))

    assert {:ok, _frame} =
             Protocol.encode_client_frame("push_subscribe", fields, 1, <<>>, version: 3)

    longest = %{fields | "address" => String.duplicate("a", 256)}

    assert {:ok, _event} =
             Protocol.decode_client_frame(client_frame("push_subscribe", 1, longest, <<>>, 3))
  end

  # Each field outside its shape is the malformed frame push_register's is.
  test "push_subscribe refuses each field outside its shape" do
    fields = push_subscription()
    point = Base.url_decode64!(fields["p256dh"], padding: false)
    secret = Base.url_decode64!(fields["auth"], padding: false)
    <<_first, rest::binary-64>> = point

    refused = [
      {"service", "apns"},
      {"service", "FCM"},
      {"service", "webpush"},
      {"service", 7},
      {"address", ""},
      {"address", String.duplicate("a", 257)},
      {"address", "address/with/slashes"},
      {"address", "address with space"},
      # A registration token's colon: the relay takes an installation id.
      {"address", "dK3vQ8pLmX2:APA91bH7xZ"},
      {"address", "adresse-é"},
      {"address", 22},
      {"p256dh", Base.url_encode64(<<5, rest::binary>>, padding: false)},
      {"p256dh", Base.url_encode64(binary_part(point, 0, 64), padding: false)},
      {"p256dh", Base.url_encode64(point, padding: true)},
      {"p256dh", Base.encode64(point)},
      {"p256dh", non_canonical(fields["p256dh"])},
      # 65 bytes, the first 0x04, and no point on P-256.
      {"p256dh", Base.url_encode64(<<4, 1::256, 1::256>>, padding: false)},
      {"auth", Base.url_encode64(secret <> <<0>>, padding: false)},
      {"auth", Base.url_encode64(secret, padding: true)},
      {"auth", non_canonical(fields["auth"])},
      {"auth", 16}
    ]

    for {field, value} <- refused do
      frame = client_frame("push_subscribe", 1, %{fields | field => value}, <<>>, 3)

      assert {:error, {:invalid_field, ^field}} = Protocol.decode_client_frame(frame),
             inspect({field, value})
    end

    for field <- Map.keys(fields) do
      frame = client_frame("push_subscribe", 1, Map.delete(fields, field), <<>>, 3)
      assert {:error, {:missing_field, ^field}} = Protocol.decode_client_frame(frame), field
    end
  end

  # A phone at protocol 2 never sends it, and an event protocol 2 does not
  # know is the unknown event it was before, whatever it carries.
  test "push_subscribe at protocol 2 is the unknown event it always was" do
    for fields <- [push_subscription(), %{}] do
      assert {:error, {:unknown_event, "push_subscribe"}} =
               Protocol.decode_client_frame(client_frame("push_subscribe", 1, fields))

      assert {:error, {:unknown_event, "push_subscribe"}} =
               Protocol.encode_client_frame("push_subscribe", fields, 1, <<>>, [])
    end
  end

  # Push through the relay rides protocol 3 (M99 §14): at 3 the push list may
  # name `fcm`, beside `apns` or alone; at 2 it never does.
  test "hello_ack names fcm at protocol 3, and never at 2" do
    ack = hello_ack_payload()

    for push <- [["fcm"], ["apns", "fcm"]] do
      with_fcm = put_in(ack, ["caps", "push"], push)
      assert {:ok, _frame} = Protocol.encode_server_frame("hello_ack", with_fcm, 1, <<>>, [])

      assert {:error, {:invalid_field, "caps.push"}} =
               Protocol.encode_server_frame("hello_ack", with_fcm, 1, <<>>, version: 2)
    end

    for push <- [[], ["apns"]], version <- [2, 3] do
      without = put_in(ack, ["caps", "push"], push)

      assert {:ok, _frame} =
               Protocol.encode_server_frame("hello_ack", without, 1, <<>>, version: version)
    end

    for push <- [["fcm", "fcm"], ["webpush"], ["apns", "webpush"], ["FCM"]] do
      payload = put_in(ack, ["caps", "push"], push)

      assert {:error, {:invalid_field, "caps.push"}} =
               Protocol.encode_server_frame("hello_ack", payload, 1),
             inspect(push)
    end
  end

  test "pair_approved names fcm at protocol 3, and never at 2" do
    approved = %{
      "device_id" => "device-1",
      "candidates" => [],
      "profiles" => [%{"id" => "main", "name" => "Fermix"}],
      "push_salt" => Base.encode64(:binary.copy(<<7>>, 32)),
      "primary_epoch" => 3
    }

    for push <- [["fcm"], ["apns", "fcm"]] do
      payload = Map.put(approved, "push", push)
      assert {:ok, _frame} = Protocol.encode_server_frame("pair_approved", payload, 1)

      assert {:error, {:invalid_field, "push"}} =
               Protocol.encode_server_frame("pair_approved", payload, 1, <<>>, version: 2)
    end
  end

  test "fails loudly on malformed, oversized, and unknown frames" do
    assert {:error, :truncated_frame} = Protocol.decode_client_frame(<<0, 0, 0>>)
    assert {:error, :invalid_json} = Protocol.decode_client_frame(<<0, 0, 0, 1, ?{>>)

    assert {:error, {:header_too_large, 4_097, 4_096}} =
             Protocol.decode_client_frame(<<4_097::32, 0>>)

    assert {:error, {:unknown_event, "bogus"}} =
             Protocol.decode_client_frame(client_frame("bogus", 1, %{}))
  end

  test "encodes the strengthened server handshake and reliability events" do
    assert {:ok, hello} =
             Protocol.encode_server_frame(
               "hello_ack",
               %{
                 "session_id" => "s-1",
                 "min_version" => 2,
                 "max_version" => 3,
                 "profiles" => [%{"id" => "main", "name" => "Fermix"}],
                 "candidates" => [],
                 "history_head_seq" => 9,
                 "read_up_to_seq" => 8,
                 "caps" => %{"max_media_bytes" => 20_971_520, "commands" => []},
                 "primary_epoch" => 1
               },
               1
             )

    assert {:ok, decoded} = decode_frame(hello)
    assert decoded.header["min_version"] == 2
    assert decoded.header["max_version"] == 3
    assert decoded.header["primary_epoch"] == 1

    assert {:ok, _accepted} =
             Protocol.encode_server_frame(
               "accepted",
               %{"client_msg_id" => "c-1", "duplicate" => false},
               2
             )

    assert {:ok, _status} =
             Protocol.encode_server_frame(
               "attach_status",
               %{"attach_id" => "a-1", "status" => "present"},
               3
             )
  end

  test "approval requires bounded approve and deny command routes" do
    payload = %{
      "approval_id" => "approval-1",
      "kind" => "sandbox",
      "text" => "Allow access?",
      "token" => "opaque-token",
      "ttl_s" => 60,
      "approve_command" => "/confirm opaque-token",
      "deny_command" => "/deny opaque-token"
    }

    assert {:ok, _frame} = Protocol.encode_server_frame("approval", payload, 4)

    for field <- ~w(approve_command deny_command) do
      assert {:ok, _frame} =
               Protocol.encode_server_frame(
                 "approval",
                 Map.put(payload, field, String.duplicate("x", 1_024)),
                 4
               )

      assert {:error, {:missing_field, ^field}} =
               Protocol.encode_server_frame("approval", Map.delete(payload, field), 4)

      assert {:error, {:invalid_field, ^field}} =
               Protocol.encode_server_frame("approval", Map.put(payload, field, ""), 4)

      assert {:error, {:invalid_field, ^field}} =
               Protocol.encode_server_frame(
                 "approval",
                 Map.put(payload, field, String.duplicate("x", 1_025)),
                 4
               )
    end
  end

  test "encodes outbound media as a bounded three-event state machine" do
    hash = String.duplicate("b", 64)

    assert {:ok, _begin} =
             Protocol.encode_server_frame(
               "media_begin",
               %{
                 "ref" => hash,
                 "server_seq" => 7,
                 "kind" => "document",
                 "mime" => "application/pdf",
                 "size_bytes" => 3,
                 "sha256" => hash,
                 "filename" => "a.pdf"
               },
               4
             )

    assert {:ok, chunk} =
             Protocol.encode_server_frame(
               "media_chunk",
               %{"ref" => hash, "index" => 0},
               5,
               "pdf"
             )

    assert {:ok, %{bytes: "pdf"}} = decode_frame(chunk)

    assert {:ok, _end} =
             Protocol.encode_server_frame("media_end", %{"ref" => hash, "sha256" => hash}, 6)
  end

  # The phone stops one request's turn the way the Mac does, and hears a row
  # written elsewhere (a Mac message, a Mac turn's reply) as the Mac hears one.
  test "carries the shared cancel and row with the companion's shapes" do
    cancel = %{"profile_id" => "main", "client_msg_id" => "phone-1"}

    assert {:ok, %{type: "cancel"}} =
             Protocol.decode_client_frame(client_frame("cancel", 1, cancel))

    assert {:error, {:missing_field, "client_msg_id"}} =
             Protocol.decode_client_frame(client_frame("cancel", 1, %{"profile_id" => "main"}))

    row = %{
      "profile_id" => "main",
      "server_seq" => 7,
      "role" => "user",
      "text" => "from the Mac",
      "ts" => "2026-09-27T09:00:00Z",
      "media_refs" => []
    }

    assert {:ok, _frame} = Protocol.encode_server_frame("row", row, 1)

    for field <- ~w(ts media_refs) do
      assert {:error, {:missing_field, ^field}} =
               Protocol.encode_server_frame("row", Map.delete(row, field), 1)
    end
  end

  # Mobile protocol 2 ends every turn: `turn_done` is this wire's own event,
  # not the shared chat vocabulary's, so the companion export does not move.
  test "a turn ends with turn_done, and a rewritten draft is sent whole" do
    assert {:ok, frame} = Protocol.encode_server_frame("turn_done", %{"turn_id" => "turn-c-1"}, 1)
    assert {:ok, %{header: %{"t" => "turn_done", "turn_id" => "turn-c-1"}}} = decode_frame(frame)

    assert {:error, {:missing_field, "turn_id"}} =
             Protocol.encode_server_frame("turn_done", %{}, 1)

    assert {:error, {:invalid_field, "turn_id"}} =
             Protocol.encode_server_frame("turn_done", %{"turn_id" => ""}, 1)

    refute "turn_done" in FermixCore.Companion.Protocol.shared_server_events()

    delta = %{"turn_id" => "turn-c-1", "text" => "Hello there", "replace" => true}
    assert {:ok, frame} = Protocol.encode_server_frame("text_delta", delta, 2)
    assert {:ok, %{header: %{"replace" => true}}} = decode_frame(frame)
  end

  # A reconnecting phone asks how the requests it never saw end stand.
  test "request_status names 1 to 32 requests, and its page says how each stands" do
    ids = ["c-1", "c-2"]

    assert {:ok, %{type: "request_status", payload: %{"client_msg_ids" => ^ids}}} =
             Protocol.decode_client_frame(
               client_frame("request_status", 1, %{"client_msg_ids" => ids})
             )

    for bad <- [[], List.duplicate("c-1", 33), [""], [1], "c-1"] do
      assert {:error, {:invalid_field, "client_msg_ids"}} =
               Protocol.decode_client_frame(
                 client_frame("request_status", 1, %{"client_msg_ids" => bad})
               )
    end

    requests = [
      %{"client_msg_id" => "c-1", "status" => "completed", "result_server_seq" => 14},
      %{"client_msg_id" => "c-2", "status" => "failed", "error" => "cancelled"},
      %{"client_msg_id" => "c-3", "status" => "running", "turn_id" => "turn-c-3"}
    ]

    assert {:ok, _frame} =
             Protocol.encode_server_frame("request_status_page", %{"requests" => requests}, 1)

    assert {:ok, _frame} =
             Protocol.encode_server_frame("request_status_page", %{"requests" => []}, 1)

    for bad <- [
          [%{"client_msg_id" => "c-1", "status" => "lost"}],
          [%{"client_msg_id" => "", "status" => "running"}],
          [%{"client_msg_id" => "c-1", "status" => "failed", "error" => ""}],
          [%{"client_msg_id" => "c-1", "status" => "completed", "result_server_seq" => 0}],
          List.duplicate(hd(requests), 33)
        ] do
      assert {:error, {:invalid_field, "requests"}} =
               Protocol.encode_server_frame("request_status_page", %{"requests" => bad}, 1)
    end
  end

  test "a request's error names the request it ends" do
    error = %{"code" => "request_failed", "message" => "attachment unavailable"}
    assert {:ok, _frame} = Protocol.encode_server_frame("error", error, 1)

    assert {:ok, frame} =
             Protocol.encode_server_frame("error", Map.put(error, "client_msg_id", "phone-1"), 1)

    assert {:ok, %{header: %{"client_msg_id" => "phone-1"}}} = decode_frame(frame)

    assert {:error, {:invalid_field, "client_msg_id"}} =
             Protocol.encode_server_frame("error", Map.put(error, "client_msg_id", ""), 1)
  end

  test "encoder accepts atom payload keys but rejects reserved envelope fields" do
    assert {:ok, frame} = Protocol.encode_server_frame("pong", %{}, 1)
    assert {:ok, %{header: %{"t" => "pong"}}} = decode_frame(frame)

    assert {:error, {:reserved_field, "v"}} =
             Protocol.encode_server_frame("pong", %{v: 99}, 1)
  end

  # FEAT-4/STB-17: an absent optional field is an absent key on this wire,
  # never an explicit null, as the companion codec already enforces.
  test "the encoder refuses an explicit null in any field" do
    preview = %{
      "in_reply_to" => 7,
      "url" => "https://example.com",
      "site" => "Example",
      "title" => "Example"
    }

    assert {:ok, _frame} = Protocol.encode_server_frame("link_preview", preview, 1)

    # Links in the sentence (note 01): the link as the row wrote it and the
    # site's icon ride the live card, optional, never empty.
    with_icon = Map.merge(preview, %{"link" => "https://e.com", "icon_ref" => "c"})
    assert {:ok, _frame} = Protocol.encode_server_frame("link_preview", with_icon, 1)

    for field <- ["link", "icon_ref"] do
      assert {:error, {:invalid_field, ^field}} =
               Protocol.encode_server_frame("link_preview", Map.put(preview, field, ""), 1)
    end

    for field <- ["description", "image_ref", "link", "icon_ref"] do
      assert {:error, {:null_field, ^field}} =
               Protocol.encode_server_frame("link_preview", Map.put(preview, field, nil), 1)

      assert {:error, {:null_field, ^field}} =
               Protocol.encode_server_event(
                 "link_preview",
                 Map.put(preview, field, nil),
                 1,
                 <<>>,
                 []
               )
    end

    assert {:error, {:null_field, "client_msg_id"}} =
             Protocol.encode_server_frame(
               "error",
               %{"code" => "x", "message" => "y", "client_msg_id" => nil},
               1
             )
  end

  test "encoder can pin a supported session version" do
    assert {:ok, frame} =
             Protocol.encode_server_frame("pong", %{}, 1, <<>>, version: 2)

    assert {:ok, %{header: %{"v" => 2}}} = decode_frame(frame)

    assert {:ok, frame} = Protocol.encode_server_frame("pong", %{}, 1, <<>>, version: 3)
    assert {:ok, %{header: %{"v" => 3}}} = decode_frame(frame)

    assert {:error, :client_too_new} =
             Protocol.encode_server_frame("pong", %{}, 1, <<>>, version: 4)

    assert {:error, :client_too_old} =
             Protocol.encode_server_frame("pong", %{}, 1, <<>>, version: 1)
  end

  defp client_frame(type, seq, fields, bytes \\ <<>>, version \\ 2) do
    encode_frame(Map.merge(%{"v" => version, "t" => type, "seq" => seq}, fields), bytes)
  end

  # The phone key and secret of webpush_vectors.json's Fermix message, and an
  # invented Firebase Installation ID.
  defp push_subscription do
    %{
      "service" => "fcm",
      "address" => "cQ4vT8pLmX2bR7wZ_k1-Ns",
      "p256dh" =>
        "BA-tjEx2wOT1eHWq5MqZhSnLAWPkYti3100PmZD9lbt_6TM7fBWzl6NLxE5ZSS70gcsibTTIqjHkNTQeZP5yKRI",
      "auth" => "kG0joyQGxf9iMIqP95PJlw"
    }
  end

  defp hello_ack_payload do
    %{
      "session_id" => "s",
      "min_version" => 2,
      "max_version" => 3,
      "profiles" => [],
      "candidates" => [],
      "history_head_seq" => 0,
      "read_up_to_seq" => 0,
      "caps" => %{"commands" => [], "max_media_bytes" => 1},
      "primary_epoch" => 3
    }
  end

  # The same bytes with a nonzero bit in the last character's padding, which
  # a lenient decoder reads as the canonical text.
  defp non_canonical(text) do
    {head, last} = String.split_at(text, -1)
    alphabet = ~c"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    index = Enum.find_index(alphabet, &(&1 == hd(String.to_charlist(last))))
    head <> <<Enum.at(alphabet, index + 1)>>
  end

  defp pair_request_fields(cert_lengths) do
    %{
      "device_name" => "Owner's Pixel",
      "model" => "Google Pixel 9 Pro",
      "app_version" => "1.0.0",
      "platform" => "android",
      "attestation" => %{"kind" => "android_keymint", "cert_lengths" => cert_lengths}
    }
  end

  defp encode_frame(header, bytes) do
    json = Jason.encode!(header)
    <<byte_size(json)::32, json::binary, bytes::binary>>
  end

  defp decode_frame(<<size::32, rest::binary>>) do
    <<json::binary-size(size), bytes::binary>> = rest
    {:ok, %{header: Jason.decode!(json), bytes: bytes}}
  end

  defp decode_frame!(frame) do
    {:ok, decoded} = decode_frame(frame)
    decoded
  end

  # The client's side of an event_part run: tails in index order, then one
  # logical event.
  defp reassemble(frames) do
    frames
    |> Enum.map(&decode_frame!/1)
    |> Enum.sort_by(& &1.header["index"])
    |> Enum.map(& &1.bytes)
    |> IO.iodata_to_binary()
    |> Jason.decode!()
  end
end
