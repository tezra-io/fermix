defmodule FermixChannels.Mobile.ProtocolContractTest do
  use ExUnit.Case, async: true

  alias FermixChannels.Companion.Trips, as: CompanionTrips
  alias FermixChannels.Mobile.AppAttest
  alias FermixChannels.Mobile.Attestation
  alias FermixChannels.Mobile.CallAudio
  alias FermixChannels.Mobile.Chunks
  alias FermixChannels.Mobile.Iroh.Relays
  alias FermixChannels.Mobile.Management
  alias FermixChannels.Mobile.PairManager
  alias FermixChannels.Mobile.Peers
  alias FermixChannels.Mobile.Protocol
  alias FermixChannels.Mobile.PushRelay
  alias FermixChannels.Mobile.Router
  alias FermixChannels.Mobile.Session
  alias FermixCore.Coding.AppWords
  alias FermixCore.Coding.Deflate
  alias FermixCore.Coding.Executor.Link, as: CodingLink
  alias FermixCore.Computers.Offers
  alias FermixCore.Computers.Offers.Files, as: FilesOffer
  alias FermixCore.Computers.Origin
  alias FermixCore.Computers.Outcome
  alias FermixCore.ReplyBlocks
  alias FermixCore.Trips.Ops, as: TripOps
  alias FermixCore.Trips.Place
  alias FermixTestSupport.WireSchema

  @priv_dir Application.app_dir(:fermix_core, "priv/mobile")
  @schema_path Path.join(@priv_dir, "protocol.schema.json")
  @protocol_path Path.join(@priv_dir, "PROTOCOL.md")
  @client_fixtures Path.join(@priv_dir, "fixtures/client_events.jsonl")
  @server_fixtures Path.join(@priv_dir, "fixtures/server_events.jsonl")
  @client_binary_fixtures Path.join(@priv_dir, "fixtures/client_binary_frames.jsonl")
  @server_binary_fixtures Path.join(@priv_dir, "fixtures/server_binary_frames.jsonl")
  @pairing_links Path.join(@priv_dir, "fixtures/pairing_links.jsonl")
  @packed_line Path.join(@priv_dir, "fixtures/coding_packed_line.json")
  @coding_offer Path.join(@priv_dir, "fixtures/coding_offer.json")
  @coding_schema_path Application.app_dir(:fermix_core, "priv/companion/coding.schema.json")
  @companion_schema_path Application.app_dir(:fermix_core, "priv/companion/protocol.schema.json")
  @attestation_roots Path.join(@priv_dir, "attestation_roots.json")
  @android_signers Path.join(@priv_dir, "android_signers.json")
  @apple_app_ids Path.join(@priv_dir, "apple_app_ids.json")
  # The reasons this primary gives for a call's end and for serving none: the
  # wire carries any string, and these are the ones documented.
  @call_endings ~w(ended lost link_too_slow revoked unknown_call)
  @call_refusals ~w(voice_off no_key engine_not_for_phones)

  # The echoes the Approvals section quotes, by the end each repeats: a
  # golden reply that echoes a card agrees with the card's golden end only if
  # it is one of these for that end. An expired card has no echo.
  @echoes_by_end %{
    "approved" => ["Approved.", "Approved. Fermix will not ask this again."],
    "denied" => ["Denied.", "Not sent: the command was not approved."]
  }

  # M51 §7, M19 §7.4: the trust inputs a phone's proof is verified against are
  # exported, and a changed byte in any of them is a changed contract.
  @attestation_roots_sha256 "8997da24562d71e13562bf8e733d24273d497152e0c884d4b1a634dc02156908"
  @android_signers_sha256 "c44618046c5f1c4e65638b7fe7717ab8c24107c83d7bf70a3269f6f66b93d57e"
  @apple_app_ids_sha256 "0ca56a5a1b6cce98e9417ad96b211a35bfa413577abd28c2ad78d7f2cbd7564e"

  setup_all do
    %{
      schema: @schema_path |> File.read!() |> Jason.decode!(),
      protocol: File.read!(@protocol_path)
    }
  end

  test "schema enums and versions match the live codec", %{schema: schema} do
    assert schema["x-protocol-version"] == Protocol.protocol_version()
    {min, max} = Protocol.supported_version_range()
    assert schema["x-supported-version-range"] == %{"min" => min, "max" => max}

    assert MapSet.new(get_in(schema, ["$defs", "clientEvent", "properties", "t", "enum"])) ==
             MapSet.new(Protocol.client_events())

    assert MapSet.new(get_in(schema, ["$defs", "serverEvent", "properties", "t", "enum"])) ==
             MapSet.new(Protocol.server_events())
  end

  test "every per-event def is reachable from a discriminator", %{schema: schema} do
    raw = File.read!(@schema_path)
    # The pairing link is not a frame: the owner's QR code carries it.
    structural = ~w(clientEvent serverEvent envelope pairingLink)
    per_event_defs = Map.keys(schema["$defs"]) -- structural

    for name <- per_event_defs do
      assert raw =~ "#/$defs/#{name}", "schema def #{name} is dangling"
    end
  end

  test "schema pins strengthened fields and framing", %{schema: schema} do
    defs = schema["$defs"]
    assert schema["x-frame-format"] == "uint32be-json-length + json-header + raw-bytes"
    assert schema["x-max-json-header-bytes"] == Protocol.max_header_bytes()
    assert schema["x-max-raw-chunk-bytes"] == Protocol.max_raw_chunk_bytes()
    assert "protocol_v" in defs["hello"]["required"]
    assert "min_version" in defs["hello_ack"]["required"]
    assert "max_version" in defs["hello_ack"]["required"]
    assert "sha256" in defs["attach_begin"]["required"]
    assert "client_msg_id" in defs["accepted"]["required"]
    assert "status" in defs["attach_status"]["required"]
    assert "ref" in defs["media_begin"]["required"]
    assert "index" in defs["media_chunk"]["required"]
    assert "sha256" in defs["media_end"]["required"]
    assert "approve_command" in defs["approval"]["required"]
    assert "deny_command" in defs["approval"]["required"]
    assert defs["approval"]["properties"]["approve_command"]["minLength"] == 1
    assert defs["approval"]["properties"]["approve_command"]["maxLength"] == 1_024
    assert defs["approval"]["properties"]["deny_command"]["minLength"] == 1
    assert defs["approval"]["properties"]["deny_command"]["maxLength"] == 1_024
    # The third answer's route is a route as the other two are, and optional.
    assert defs["approval"]["properties"]["always_command"] ==
             defs["approval"]["properties"]["approve_command"]

    refute "always_command" in defs["approval"]["required"]

    for field <- ~w(device_name model app_version) do
      assert defs["pair_request"]["properties"][field]["maxLength"] ==
               PairManager.max_text_bytes()
    end
  end

  # M51 D1: a pairing presents its attestation as the request's raw tail, and
  # is answered with the push salt the phone derives its push key from.
  test "schema pins the pairing request's attestation and the approval's push salt",
       %{schema: schema} do
    defs = schema["$defs"]
    request = defs["pair_request"]

    assert request["x-raw-bytes"] == true
    assert "platform" in request["required"] and "attestation" in request["required"]
    assert request["properties"]["platform"]["enum"] == ~w(ios android)
    assert request["x-max-attestation-chain-bytes"] == Protocol.max_attestation_chain_bytes()

    assert defs["attestation"]["oneOf"] ==
             [WireSchema.ref("keymintAttestation"), WireSchema.ref("appAttestAttestation")]

    keymint = defs["keymintAttestation"]
    app_attest = defs["appAttestAttestation"]
    assert keymint["properties"]["kind"] == %{"const" => "android_keymint"}
    assert keymint["properties"]["cert_lengths"]["maxItems"] == 6
    assert app_attest["properties"]["kind"] == %{"const" => "apple_app_attest"}
    assert app_attest["required"] == ~w(kind key_id)
    assert "push_salt" in defs["pair_approved"]["required"]
  end

  # M19 §7.4 (E1): each kind of proof names its own field, and the other
  # kind's is refused, by the schema a phone vendors and by the codec alike.
  test "the schema and the codec read each kind of attestation alike", %{schema: schema} do
    [%{"header" => android}, %{"header" => iphone}] =
      @client_binary_fixtures |> jsonl() |> Enum.filter(&(&1["header"]["t"] == "pair_request"))

    assert android["attestation"]["kind"] == "android_keymint"
    assert iphone["attestation"] |> Map.keys() |> Enum.sort() == ~w(key_id kind)
    assert {iphone["platform"], iphone["attestation"]["kind"]} == {"ios", "apple_app_attest"}
    assert byte_size(Base.decode64!(iphone["attestation"]["key_id"])) == 32

    tail = :binary.copy("a", 12)
    key_id = iphone["attestation"]["key_id"]

    for {attestation, legal?} <- [
          {%{"kind" => "android_keymint", "cert_lengths" => [12]}, true},
          {%{"kind" => "apple_app_attest", "key_id" => key_id}, true},
          # A field neither side knows is carried and ignored, as everywhere
          # on this wire; only the other kind's own field is refused.
          {%{"kind" => "android_keymint", "cert_lengths" => [12], "later" => 1}, true},
          {%{"kind" => "apple_app_attest", "key_id" => key_id, "later" => 1}, true},
          {%{"kind" => "android_keymint", "cert_lengths" => [12], "key_id" => key_id}, false},
          {%{"kind" => "apple_app_attest", "key_id" => key_id, "cert_lengths" => [12]}, false},
          {%{"kind" => "apple_app_attest"}, false},
          {%{"kind" => "android_keymint"}, false},
          {%{"kind" => "apple_app_attest", "key_id" => Base.encode64(<<1::248>>)}, false},
          {%{
             "kind" => "apple_app_attest",
             "key_id" => "not base64 not base64 not base64 not base64="
           }, false},
          {%{"kind" => "windows_hello", "key_id" => key_id}, false}
        ] do
      header = %{iphone | "attestation" => attestation}

      assert WireSchema.errors(header, WireSchema.ref("clientEvent"), schema) == [] == legal?,
             "the schema on #{inspect(attestation)}"

      assert match?({:ok, _event}, Protocol.decode_client_frame(frame(header, tail))) == legal?,
             "the codec on #{inspect(attestation)}"
    end
  end

  # M19 §7.4 (E2): an iPhone's assertion rides its hello, bounded.
  test "the schema publishes a hello's assertion as the codec reads it", %{schema: schema} do
    assertion = schema["$defs"]["hello"]["properties"]["attest_assertion"]
    assert assertion["maxLength"] == Protocol.max_attest_assertion_chars()
    refute "attest_assertion" in schema["$defs"]["hello"]["required"]

    hello = Enum.find(jsonl(@client_fixtures), &is_map_key(&1, "attest_assertion"))
    assert {:ok, _assertion} = Base.decode64(hello["attest_assertion"])
    assert byte_size(hello["attest_assertion"]) in 256..Protocol.max_attest_assertion_chars()

    for {value, legal?} <- [
          {hello["attest_assertion"], true},
          {String.duplicate("AAAA", 128), true},
          {String.duplicate("AAAA", 129), false},
          {"", false},
          {"not base64!", false}
        ] do
      header = %{hello | "attest_assertion" => value}

      assert WireSchema.errors(header, WireSchema.ref("clientEvent"), schema) == [] == legal?
      assert match?({:ok, _event}, Protocol.decode_client_frame(frame(header))) == legal?
    end
  end

  # D1(b) and D1(e): every error message is bounded, and every list of
  # candidates a phone is given keeps the same best-first few.
  test "schema pins the error message and candidate bounds the daemon keeps", %{schema: schema} do
    defs = schema["$defs"]
    message = defs["error"]["properties"]["message"]
    assert message["maxLength"] == 512
    assert message["x-max-bytes"] == 512

    for def <- ~w(hello_ack pair_approved) do
      assert defs[def]["properties"]["candidates"]["maxItems"] == Session.max_candidates()
    end

    link_candidates = defs["pairingLink"]["properties"]["candidates"]["contentSchema"]
    assert link_candidates["maxItems"] == Session.max_candidates()
  end

  test "schema pins the continuation frames and the event cap", %{schema: schema} do
    defs = schema["$defs"]
    cap = Protocol.max_event_bytes()
    parts = div(cap + Protocol.max_raw_chunk_bytes() - 1, Protocol.max_raw_chunk_bytes())

    assert schema["x-max-event-bytes"] == cap
    assert schema["x-max-event-parts"] == parts
    assert defs["event_part"]["x-raw-bytes"] == true
    assert defs["event_part"]["properties"]["count"]["maximum"] == parts
    assert defs["event_part"]["properties"]["index"]["maximum"] == parts - 1
    assert "event_part" in Protocol.server_events()
    refute "event_part" in Protocol.client_events()

    for def <- ~w(text_done row historyMessage) do
      assert defs[def]["properties"]["truncated"] == %{"const" => true}
    end
  end

  # The phone is told why a pairing ended in the words management uses, and
  # only in words a closing window can produce: a waiting phone's ending, or
  # its attestation refused before the owner was asked (M51 §7).
  test "pair_denied names every way a pairing can end", %{schema: schema} do
    sent =
      [
        :denied,
        :expired,
        :cancelled,
        :device_disconnected,
        :attestation,
        :attestation_unavailable,
        :platform_unsupported
      ]
      |> Enum.map(&(&1 |> PairManager.outcome_reason() |> Atom.to_string()))

    # `busy` ends one phone's attempt and no window: another phone's request
    # waits for the owner, and goes on (M1 §7.4, E10).
    assert schema["$defs"]["pair_denied"]["properties"]["reason"]["enum"] == sent ++ ["busy"]
    assert %{"t" => "pair_denied"} = Enum.find(jsonl(@server_fixtures), &(&1["reason"] == "busy"))
    assert "timeout" in sent
  end

  # The verifier reads both files when it compiles; these are the bytes it
  # read.
  test "the attestation trust inputs are the pinned bytes, read by the verifier" do
    assert sha256_file(@attestation_roots) == @attestation_roots_sha256
    assert sha256_file(@android_signers) == @android_signers_sha256
    assert sha256_file(@apple_app_ids) == @apple_app_ids_sha256

    roots = @attestation_roots |> File.read!() |> Jason.decode!()
    assert roots["source"] == "https://android.googleapis.com/attestation/root"
    loaded = Attestation.roots()

    assert Enum.map(loaded, &sha256(&1.der)) == Enum.map(roots["roots"], & &1["sha256"])

    signers = @android_signers |> File.read!() |> Jason.decode!()
    assert %{package: package, signers: by_digest} = Attestation.signers()
    assert package == signers["package"]

    # A map has no order, so both sides are compared sorted.
    assert Enum.sort(
             Enum.map(by_digest, fn {digest, role} ->
               {Base.encode16(digest, case: :lower), Atom.to_string(role)}
             end)
           ) ==
             Enum.sort(Enum.map(signers["signers"], &{&1["sha256"], &1["role"]}))
  end

  # Apple's root sits beside Google's, under a key of its own, and the apps an
  # iPhone may pair as are a file of their own: the checker reads both when it
  # compiles, and these are the bytes it read.
  test "an iPhone's trust inputs are the pinned bytes, read by its checker" do
    roots = @attestation_roots |> File.read!() |> Jason.decode!()
    apple = roots["apple_app_attest"]

    assert apple["source"] ==
             "https://www.apple.com/certificateauthority/Apple_App_Attestation_Root_CA.pem"

    assert [%{"sha256" => digest, "pem" => pem}] = apple["roots"]
    assert Enum.map(AppAttest.roots(), &sha256(&1.der)) == [digest]
    assert [{:Certificate, der, :not_encrypted}] = :public_key.pem_decode(pem)
    assert sha256(der) == digest
    refute digest in Enum.map(roots["roots"], & &1["sha256"])

    listed = @apple_app_ids |> File.read!() |> Jason.decode!()

    assert AppAttest.app_ids() ==
             Enum.map(listed["entries"], fn entry ->
               %{
                 role: String.to_existing_atom(entry["role"]),
                 app_id: entry["app_id"],
                 environment: String.to_existing_atom(entry["environment"]),
                 categories: entry["categories"]
               }
             end)

    # A release is a TestFlight or App Store build in the production
    # environment, and never a build signed for development.
    assert [
             %{role: :release, environment: :production, categories: [2, 4]},
             %{role: :development, environment: :development, categories: [3]}
           ] = AppAttest.app_ids()

    assert AppAttest.platforms() == ["ios"]
  end

  test "documentation tells an iPhone how it pairs and how each session is served", %{
    protocol: protocol
  } do
    for told <- [
          "apple_app_attest",
          "apple_app_ids.json",
          ~s|SHA-256("fermix-mobile-attest-v2" \|\| secret \|\| noise_pk)|,
          ~s|SHA-256("fermix-mobile-session-v2" \|\| h)|,
          "hashed twice",
          "never by its flags byte",
          "`attestation refused`",
          ~s|`pair_denied{reason: "busy"}`|,
          "`pairing busy`",
          "one session at a time",
          "The iOS Simulator cannot pair",
          "A link without it is from a daemon that pairs Android phones alone"
        ] do
      assert protocol =~ told, "PROTOCOL.md does not say: #{told}"
    end

    refute protocol =~ "no iPhone app exists"
  end

  test "documentation tells an operator what cannot pair", %{protocol: protocol} do
    assert protocol =~ "attestation_roots.json"
    assert protocol =~ "android_signers.json"
    assert protocol =~ "An emulator"
    assert protocol =~ "attestation_unavailable"
    assert protocol =~ "platform_unsupported"
    assert protocol =~ "whether its attestation verified or not"
    refute protocol =~ "does not verify it yet"
  end

  # Absent optional fields are absent keys on this wire: every producer drops a
  # nil instead of shipping an explicit null, so no exported field may declare
  # `null` as an accepted type. Derived from the schema itself, so a field added
  # later joins the rule without anyone remembering to extend a list here.
  test "no exported field accepts an explicit null", %{schema: schema, protocol: protocol} do
    assert WireSchema.null_typed_paths(schema, "#") == []
    assert protocol =~ "optional by omission"
    assert protocol =~ "absent, never null"

    planted = %{
      "$defs" => %{
        "mediaRef" => %{"properties" => %{"filename" => %{"type" => ["string", "null"]}}}
      }
    }

    assert WireSchema.null_typed_paths(planted, "#") == [
             "#/$defs/mediaRef/properties/filename/type"
           ]

    for header <- client_headers() ++ server_headers() do
      assert WireSchema.null_values(header, "#") == [], "#{header["t"]} golden carries a null"
    end
  end

  test "every client golden frame decodes with the live codec" do
    for header <- jsonl(@client_fixtures) do
      assert header["t"] in Protocol.client_events()
      assert {:ok, %{type: type}} = Protocol.decode_client_frame(frame(header))
      assert type == header["t"]
    end
  end

  test "golden fixtures cover every catalog event exactly by direction" do
    client_types =
      jsonl(@client_fixtures)
      |> Enum.concat(Enum.map(jsonl(@client_binary_fixtures), & &1["header"]))
      |> Enum.map(& &1["t"])
      |> MapSet.new()

    server_types =
      jsonl(@server_fixtures)
      |> Enum.concat(Enum.map(jsonl(@server_binary_fixtures), & &1["header"]))
      |> Enum.map(& &1["t"])
      |> MapSet.new()

    assert client_types == MapSet.new(Protocol.client_events())
    assert server_types == MapSet.new(Protocol.server_events())
  end

  test "every server golden frame is reproduced by the live codec" do
    for header <- jsonl(@server_fixtures) do
      type = Map.fetch!(header, "t")
      seq = Map.fetch!(header, "seq")
      payload = Map.drop(header, ~w(v t seq))

      assert type in Protocol.server_events()

      assert {:ok, encoded} =
               Protocol.encode_server_frame(type, payload, seq, <<>>, version: header["v"])

      assert decode_header(encoded) == header
    end
  end

  # Mobile 3 is the version in which a row may carry any number of block
  # types (M89 §06): the goldens at 3 carry an events block in each form a
  # phone decodes, none at 2 does, and a session at 2 is sent each without it.
  test "the protocol 3 goldens carry a reply's events, which a session at 2 is never sent", %{
    protocol: protocol
  } do
    headers = jsonl(@server_fixtures)
    {current, older} = Enum.split_with(headers, &(&1["v"] == Protocol.protocol_version()))

    events =
      for header <- current,
          header["t"] in ~w(text_done row history_page),
          row <- [header | Map.get(header, "messages", [])],
          %{"type" => "events"} = block <- Map.get(row, "blocks", []),
          do: {header, block}

    assert Enum.any?(events, fn {header, _block} -> header["t"] == "text_done" end)
    assert Enum.any?(events, fn {header, _block} -> header["t"] == "row" end)
    assert Enum.any?(events, fn {header, _block} -> header["t"] == "history_page" end)

    cards = for {_header, block} <- events, card <- block["events"], do: card
    assert Enum.any?(cards, &(&1["yearly"] == true))
    assert Enum.any?(cards, &(&1["change"] == "cancelled"))
    assert Enum.any?(cards, &(&1["change"] == "snoozed"))

    for header <- older, row <- [header | Map.get(header, "messages", [])] do
      refute Enum.any?(Map.get(row, "blocks", []), &(&1["type"] == "events")), inspect(header)
    end

    for {header, _block} <- events do
      payload = Map.drop(header, ~w(v t seq))
      old = ReplyBlocks.for_session(header["t"], payload, :mobile, 2, [])

      refute old |> Jason.encode!() |> String.contains?(~s("type":"events")),
             inspect(header["t"])

      assert {:ok, _frame} = Protocol.encode_server_frame(header["t"], old, 1, <<>>, version: 2)
    end

    assert protocol =~ "**Protocol 3: a row may carry any number of block types.**"
    assert protocol =~ "**An engine's hello names its window**"
  end

  # M89 §06: protocol 3 carries `trips` too, the lists' block for the owner's
  # trips: the goldens at 3 carry one for a turn that changed rows and one for
  # a turn that only read, none at 2 does, and a session at 2 is sent neither.
  test "the protocol 3 goldens carry a reply's trips, which a session at 2 is never sent", %{
    protocol: protocol
  } do
    headers = jsonl(@server_fixtures)
    {current, older} = Enum.split_with(headers, &(&1["v"] == Protocol.protocol_version()))

    trips =
      for header <- current,
          header["t"] in ~w(text_done row history_page),
          row <- [header | Map.get(header, "messages", [])],
          %{"type" => "trips"} = block <- Map.get(row, "blocks", []),
          do: {header, block}

    refs = for {_header, block} <- trips, trip <- block["trips"], do: trip
    assert Enum.any?(refs, &(&1["rows"] != []))
    assert Enum.any?(refs, &(&1["rows"] == []))

    for header <- older, row <- [header | Map.get(header, "messages", [])] do
      refute Enum.any?(Map.get(row, "blocks", []), &(&1["type"] == "trips")), inspect(header)
    end

    for {header, _block} <- trips do
      old = ReplyBlocks.for_session(header["t"], Map.drop(header, ~w(v t seq)), :mobile, 2, [])
      refute old |> Jason.encode!() |> String.contains?(~s("type":"trips"))
      assert {:ok, _frame} = Protocol.encode_server_frame(header["t"], old, 1, <<>>, version: 2)
    end

    assert protocol =~ "A `trips` block is the companion socket's too"
  end

  # A block type added after protocol 3 rides no new version: a phone names
  # the ones it draws in its hello (`caps.phone.draws`), and the golden hello
  # names both types sent by name. The schema says what a phone sends; the
  # codec reads more than it, so a later phone that names more, or a name of
  # a form this engine does not expect, keeps its chat. It refuses the hello
  # `invalid_field` (`caps.phone`) only for a `phone` that is not an object or
  # a `draws` that is not a list, and the engine reads the first 32 entries,
  # skipping one that is not a name (`Protocol.phone_draws/1`).
  test "a phone's hello names the block types it draws; the codec refuses only a wrong shape",
       %{schema: schema, protocol: protocol} do
    [hello] = Enum.filter(client_headers(), &get_in(&1, ["caps", "phone"]))
    assert hello["caps"] == %{"phone" => %{"draws" => ["choices", "email_drafts"]}}
    assert hello["v"] == Protocol.protocol_version()
    refute Map.has_key?(hello, "platform")

    draws = get_in(schema, ~w($defs hello properties caps properties phone properties draws))
    assert draws["maxItems"] == ReplyBlocks.max_hello_draws()
    assert draws["items"]["pattern"] == "^[a-z][a-z0-9_]{0,31}$"

    names = for n <- 1..ReplyBlocks.max_hello_draws(), do: "type_#{n}"
    longest = "a" <> String.duplicate("b", 31)

    # Each `caps`, and the names the engine reads of it.
    as_sent = [
      {%{"phone" => %{"draws" => ["choices", "email_drafts"]}}, ["choices", "email_drafts"]},
      {%{"phone" => %{"draws" => []}}, []},
      {%{"phone" => %{}}, []},
      {%{"phone" => %{"draws" => ["places", "maps", "choices", "choices"], "later" => 1}},
       ["places", "maps", "choices", "choices"]},
      {%{"phone" => %{"draws" => names}}, names},
      {%{"phone" => %{"draws" => [longest]}}, [longest]},
      {%{"phone" => %{"draws" => ["choices"]}, "computer" => %{"machine_settings" => true}},
       ["choices"]}
    ]

    read_past_the_schema = [
      {%{"phone" => %{"draws" => names ++ ["choices", "type_34"]}}, names},
      {%{"phone" => %{"draws" => Enum.map(1..40, &"type_#{&1}")}}, names},
      {%{"phone" => %{"draws" => [longest <> "c", "choices"]}}, ["choices"]},
      {%{"phone" => %{"draws" => ["Choices", "_choices", "1st", ""]}}, []},
      {%{"phone" => %{"draws" => ["email-drafts", "choices"]}}, ["choices"]},
      {%{"phone" => %{"draws" => [7, nil, %{"a" => 1}, ["choices"], "email_drafts"]}},
       ["email_drafts"]}
    ]

    for {caps, read} <- as_sent ++ read_past_the_schema do
      header = Map.put(hello, "caps", caps)

      assert {:ok, %{payload: payload}} = Protocol.decode_client_frame(frame(header)),
             inspect(caps)

      assert Protocol.phone_draws(payload) == read, inspect(caps)
      assert client_errors(header, schema) == [] == {caps, read} in as_sent, inspect(caps)
    end

    refused = [
      %{"phone" => %{"draws" => "choices"}},
      %{"phone" => %{"draws" => %{"choices" => true}}},
      %{"phone" => %{"draws" => 7}},
      %{"phone" => ["choices"]},
      %{"phone" => "draws"}
    ]

    for caps <- refused do
      header = Map.put(hello, "caps", caps)

      assert {:error, {:invalid_field, "caps.phone"}} =
               Protocol.decode_client_frame(frame(header)),
             inspect(caps)

      refute client_errors(header, schema) == [], inspect(caps)
    end

    assert protocol =~ "### What a phone draws"
    assert protocol =~ "`caps?`"
    assert protocol =~ "skips an entry it cannot read"
  end

  # The goldens are what a phone that named `choices` and `email_drafts` is
  # sent, and a Fermix app's connection on companion 8 that named them too.
  # The row the engine stores ends with each draft's words, so a phone that
  # named none, one at protocol 2, and a connection that named none or is on
  # companion 7, are sent that whole text and neither block.
  test "a phone that named the types sent by name is sent the goldens, every other reader the whole",
       %{schema: schema, protocol: protocol} do
    named = ["choices", "email_drafts"]
    goldens = named_goldens()

    assert Enum.any?(goldens, &match?({%{"t" => "text_done"}, %{"type" => "choices"}}, &1))
    assert Enum.any?(goldens, &match?({%{"t" => "text_done"}, %{"type" => "email_drafts"}}, &1))
    assert Enum.any?(goldens, &match?({%{"t" => "row"}, %{"type" => "email_drafts"}}, &1))

    assert Enum.any?(
             goldens,
             &match?({%{"t" => "history_page"}, %{"type" => "email_drafts"}}, &1)
           )

    drafts =
      for {_header, %{"type" => "email_drafts"} = block} <- goldens,
          draft <- block["drafts"],
          do: draft

    assert Enum.any?(drafts, &match?(%{"from" => from} when not is_map_key(from, "address"), &1))
    assert Enum.any?(drafts, &Map.has_key?(&1, "cc"))
    assert Enum.any?(drafts, &Map.has_key?(&1, "bcc"))
    assert Enum.any?(drafts, &match?(%{"from" => %{"plugin" => "agentmail"}}, &1))
    # A draft made with no mail plugin connected, its recipient not known yet.
    assert Enum.any?(drafts, &(not is_map_key(&1, "from") and not is_map_key(&1, "to")))
    assert Enum.any?(goldens, fn {header, _block} -> "" in row_texts(header) end)

    for header <- goldens |> Enum.map(&elem(&1, 0)) |> Enum.uniq() do
      type = header["t"]
      golden = payload(header)
      stored = stored_rows(golden)

      assert ReplyBlocks.for_session(type, stored, :mobile, 3, named) == golden
      assert ReplyBlocks.for_session(type, stored, :companion, 8, named) == golden
      assert {:ok, _frame} = encode_at(header, type, golden)
      assert server_errors(header, schema) == [], type

      for {wire, version, named} <- [
            {:mobile, 3, []},
            {:mobile, 2, named},
            {:companion, 8, []},
            {:companion, 7, named}
          ] do
        sent = ReplyBlocks.for_session(type, stored, wire, version, named)
        assert sent == without_named(stored), "#{type} to #{wire} #{version} #{inspect(named)}"
        assert {:ok, _frame} = encode_at(header, type, sent)
      end
    end

    assert protocol =~ "**A row's text differs by reader.**"
  end

  # A reader builds its decoder from the goldens, so they keep the key order
  # the shapes are documented in.
  test "the goldens of the types sent by name keep the documented key order" do
    lines =
      @server_fixtures
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.filter(&(&1 =~ ~s("type":"email_drafts") or &1 =~ ~s("type":"choices")))

    assert length(lines) == 5

    for line <- lines,
        object <- ordered_objects(Jason.decode!(line, objects: :ordered_objects)) do
      keys = Enum.map(object.values, &elem(&1, 0))
      assert keys == documented_order(keys), inspect(keys)
    end
  end

  test "binary fixture wrappers reconstruct and round-trip exact frames" do
    for fixture <- jsonl(@client_binary_fixtures) do
      bytes = Base.decode64!(fixture["bytes_b64"])
      assert {:ok, event} = Protocol.decode_client_frame(frame(fixture["header"], bytes))
      assert event.bytes == bytes
    end

    for fixture <- jsonl(@server_binary_fixtures) do
      header = fixture["header"]
      bytes = Base.decode64!(fixture["bytes_b64"])

      assert {:ok, encoded} =
               Protocol.encode_server_frame(
                 header["t"],
                 Map.drop(header, ~w(v t seq)),
                 header["seq"],
                 bytes,
                 version: header["v"]
               )

      assert encoded == frame(header, bytes)
    end
  end

  # A phone concatenates a run's tails in index order and reads the result as
  # the event it names, with the run's `v` and its first frame's `seq`.
  test "every event_part run in the fixtures reassembles into an event the phone accepts",
       %{schema: schema} do
    runs =
      @server_binary_fixtures
      |> jsonl()
      |> Enum.filter(&(&1["header"]["t"] == "event_part"))
      |> Enum.chunk_by(& &1["header"]["count"])

    assert runs != []

    for [first | _rest] = run <- runs do
      assert Enum.map(run, & &1["header"]["index"]) == Enum.to_list(0..(length(run) - 1))
      assert Enum.map(run, & &1["header"]["count"]) == List.duplicate(length(run), length(run))
      seqs = Enum.map(run, & &1["header"]["seq"])
      assert seqs == Enum.to_list(hd(seqs)..(hd(seqs) + length(run) - 1))

      logical = run |> Enum.map(&Base.decode64!(&1["bytes_b64"])) |> IO.iodata_to_binary()
      event = Jason.decode!(logical)
      refute Map.has_key?(event, "v") or Map.has_key?(event, "seq")

      header = Map.merge(event, %{"v" => first["header"]["v"], "seq" => hd(seqs)})
      assert WireSchema.errors(header, WireSchema.ref("serverEvent"), schema) == []

      assert {:ok, _frame} =
               Protocol.encode_server_frame(event["t"], Map.delete(event, "t"), hd(seqs))
    end
  end

  # Links in the sentence (note 01): the live card carries the link as the row
  # wrote it and the site's icon, each bounded as the stored card bounds it,
  # and a golden of each shape carries both.
  test "the live link_preview carries link and icon_ref as the stored card does", %{
    schema: schema,
    protocol: protocol
  } do
    card = schema["$defs"]["linkPreviewCard"]["properties"]
    live = schema["$defs"]["link_preview"]["properties"]

    for field <- ~w(link url site title description image_ref icon_ref) do
      assert live[field] == card[field], "#{field} differs between the live and stored card"
    end

    assert card["link"]["maxLength"] == 2_048
    assert card["icon_ref"] == card["image_ref"]
    refute "link" in schema["$defs"]["link_preview"]["required"]
    refute "icon_ref" in schema["$defs"]["link_preview"]["required"]

    golden = Enum.find(server_headers(), &(&1["t"] == "link_preview" and &1["icon_ref"]))
    assert %{"link" => _link, "image_ref" => _image, "icon_ref" => _icon} = golden

    paged =
      server_headers()
      |> Enum.filter(&(&1["t"] == "history_page"))
      |> Enum.flat_map(& &1["messages"])
      |> Enum.flat_map(&Map.get(&1, "link_previews", []))

    assert Enum.any?(paged, &match?(%{"link" => _, "icon_ref" => _}, &1))

    preview = %{"in_reply_to" => 12, "url" => "https://e.com", "site" => "E", "title" => "T"}
    long_link = Map.put(preview, "link", "https://e.com/" <> String.duplicate("é", 1_020))

    assert ["link: more than 2048 bytes"] =
             server_errors(server_event("link_preview", long_link), schema)

    assert protocol =~
             "| `link_preview` | `in_reply_to`, `url`, `site`, `title`; `link?`, `description?`, `image_ref?`, `icon_ref?` |"

    assert protocol =~ "64 KiB"
    assert protocol =~ "SVG"
  end

  test "every golden fixture validates against the vendored schema", %{schema: schema} do
    for header <- client_headers() do
      assert WireSchema.errors(header, WireSchema.ref("clientEvent"), schema) == [],
             "client #{header["t"]}"
    end

    for header <- server_headers() do
      assert WireSchema.errors(header, WireSchema.ref("serverEvent"), schema) == [],
             "server #{header["t"]}"
    end
  end

  # A gate that accepts everything proves nothing, so the drift the schema is
  # supposed to catch is exercised directly: a `history_page` carrying raw store
  # rows (no `ts`, no `media_refs`) is exactly what shipped before the projection.
  test "the schema refuses frames that drift from the exported shape", %{schema: schema} do
    store_row = %{
      "agent_id" => "agent",
      "owner_id" => "owner",
      "profile_id" => "main",
      "server_seq" => 12,
      "role" => "assistant",
      "content" => "Hello",
      "created_at" => "2026-08-12T12:00:00Z"
    }

    page = %{
      "profile_id" => "main",
      "messages" => [store_row],
      "next_after_seq" => 12,
      "history_head_seq" => 12
    }

    assert ["messages: " <> _reason | _rest] =
             server_errors(server_event("history_page", page), schema)

    refute server_errors(server_event("future_event", %{}), schema) == []
    refute server_errors(%{"v" => 2, "t" => "pong", "seq" => 0}, schema) == []
    assert server_errors(%{"v" => 2, "t" => "pong", "seq" => 1}, schema) == []

    bad_caps = %{"commands" => [%{"name" => "help"}], "max_media_bytes" => 1}
    hello_ack = server_event("hello_ack", Map.put(hello_ack_payload(), "caps", bad_caps))
    refute server_errors(hello_ack, schema) == []

    for push <- [["web"], ["fcm"]] do
      push_caps = %{"commands" => [], "max_media_bytes" => 1, "push" => push}
      hello_ack = server_event("hello_ack", Map.put(hello_ack_payload(), "caps", push_caps))
      refute server_errors(hello_ack, schema) == [], inspect(push)
    end
  end

  # One protocol number keeps one shape of an event: push_register is the
  # definition engine 0.16.0 shipped protocol 2 with, field for field.
  test "the schema's push_register is the one protocol 2 shipped with", %{schema: schema} do
    assert schema["$defs"]["push_register"] == %{
             "allOf" => [%{"$ref" => "#/$defs/envelope"}],
             "required" => ["v", "t", "seq", "apns_token", "environment"],
             "properties" => %{
               "t" => %{"const" => "push_register"},
               "apns_token" => %{"type" => "string", "minLength" => 1},
               "environment" => %{"enum" => ["development", "production"]}
             }
           }

    register = fn fields -> Map.merge(%{"v" => 2, "t" => "push_register", "seq" => 1}, fields) end
    client = schema["$defs"]["clientEvent"]

    assert WireSchema.errors(
             register.(%{"apns_token" => "t", "environment" => "production"}),
             client,
             schema
           ) == []

    for fields <- [
          %{"apns_token" => "t"},
          %{"platform" => "ios", "token" => "t", "environment" => "production"},
          %{"platform" => "android", "token" => "t"}
        ] do
      refute WireSchema.errors(register.(fields), client, schema) == [], inspect(fields)
    end
  end

  # The daemon pushes through APNs and, from protocol 3, through Fermix's
  # push relay (`fcm`, M99 §14): no exported push list, and no golden frame,
  # names any other service, and none at protocol 2 names fcm, which a phone
  # app at 2 cannot read.
  test "the push catalog is apns, and fcm from protocol 3, in the schema and every golden",
       %{schema: schema} do
    assert schema["$defs"]["pushServices"]["items"]["enum"] == ["apns", "fcm"]

    for header <- client_headers() ++ server_headers() do
      allowed =
        if header["v"] >= Protocol.relay_push_version(), do: ~w(apns fcm), else: ~w(apns)

      for push <- [get_in(header, ["caps", "push"]), header["push"]], push != nil do
        assert push -- allowed == [], "#{header["t"]} at #{header["v"]} lists #{inspect(push)}"
      end
    end

    approved = Enum.find(server_headers(), &(&1["t"] == "pair_approved" and &1["v"] == 2))

    for push <- [["fcm"], ["apns", "fcm"], ["apns", "apns"], ["webpush"], ["apns", "webpush"]] do
      refute server_errors(Map.put(approved, "push", push), schema) == [], inspect(push)
      assert {:error, _reason} = encode_at(approved, "pair_approved", payload(approved, push))
    end

    approved = Enum.find(server_headers(), &(&1["t"] == "pair_approved" and &1["v"] == 3))

    for push <- [["fcm"], ["apns", "fcm"], ["apns"], []] do
      assert server_errors(Map.put(approved, "push", push), schema) == [], inspect(push)
      assert {:ok, _frame} = encode_at(approved, "pair_approved", payload(approved, push))
    end

    for push <- [["webpush"], ["apns", "webpush"], ["gcm"]] do
      refute server_errors(Map.put(approved, "push", push), schema) == [], inspect(push)
      assert {:error, _reason} = encode_at(approved, "pair_approved", payload(approved, push))
    end
  end

  # M99 §14: this daemon names fcm to every phone at protocol 3, beside apns
  # or alone, and to no desktop, so the goldens a phone vendors show exactly
  # that; nothing of the home's own key rides the wire.
  test "every phone's push list at protocol 3 names fcm, and a desktop's never", %{
    schema: schema
  } do
    lists =
      for header <- server_headers(),
          header["t"] in ["hello_ack", "pair_approved"] and header["v"] >= 3 do
        refute Map.has_key?(header, "push_key"), header["t"]
        {header["caps"]["computer"] != nil, get_in(header, ["caps", "push"]) || header["push"]}
      end

    phones = for {false, push} <- lists, do: push
    desktops = for {true, push} <- lists, do: push

    assert phones != [] and desktops != []
    assert Enum.all?(phones, &(List.last(&1) == "fcm")), inspect(phones)
    assert ["fcm"] in phones and ["apns", "fcm"] in phones
    refute Enum.any?(desktops, &("fcm" in &1)), inspect(desktops)
    refute Map.has_key?(schema["$defs"]["hello_ack"]["properties"], "push_key")
  end

  # M99 §14: push_subscribe at protocol 3, the codec and the schema alike.
  test "the schema publishes push_subscribe as the codec reads it", %{schema: schema} do
    golden = Enum.find(client_headers(), &(&1["t"] == "push_subscribe"))
    assert golden["v"] == Protocol.relay_push_version()
    assert golden["service"] in PushRelay.services()
    assert PushRelay.valid_address?(golden["address"])
    assert schema["$defs"]["push_subscribe"]["properties"]["service"]["enum"] == ["fcm"]

    for field <- ~w(service address p256dh auth) do
      assert field in schema["$defs"]["push_subscribe"]["required"], field
    end

    refute "token" in schema["$defs"]["push_subscribe"]["required"]

    older = %{golden | "v" => 2}
    refute client_errors(older, schema) == []

    assert {:error, {:unknown_event, "push_subscribe"}} =
             Protocol.decode_client_frame(frame(older))

    point = golden["p256dh"]
    secret = golden["auth"]

    for {field, value} <- [
          {"service", "apns"},
          {"address", "with space"},
          {"address", ""},
          {"address", "dK3vQ8pLmX2:APA91bH7xZ"},
          {"address", String.duplicate("a", 257)},
          {"p256dh", "A" <> String.slice(point, 1..-1//1)},
          {"p256dh", secret},
          {"auth", point},
          {"auth", String.slice(secret, 0, 21) <> "B"}
        ] do
      drifted = %{golden | field => value}
      refute client_errors(drifted, schema) == [], inspect({field, value})

      assert {:error, {:invalid_field, ^field}} = Protocol.decode_client_frame(frame(drifted)),
             inspect({field, value})
    end

    longest = %{golden | "address" => String.duplicate("a", 256)}
    assert client_errors(longest, schema) == []
    assert {:ok, _event} = Protocol.decode_client_frame(frame(longest))

    # A key off the curve has the shape the schema can say, and the codec
    # alone refuses it, as the schema's description tells a phone.
    off_curve = %{golden | "p256dh" => Base.url_encode64(<<4, 1::256, 1::256>>, padding: false)}
    assert client_errors(off_curve, schema) == []
    assert {:error, {:invalid_field, "p256dh"}} = Protocol.decode_client_frame(frame(off_curve))
    assert schema["$defs"]["push_subscribe"]["description"] =~ "a point on the curve"
  end

  # Every field protocol 2 gained after it shipped is optional, so a daemon
  # that shipped before it is still read: pair_approved requires what engine
  # 0.16.0 sent, and push, which came later, may be absent.
  test "pair_approved requires only what protocol 2 shipped with", %{schema: schema} do
    assert schema["$defs"]["pair_approved"]["required"] ==
             ~w(v t seq device_id candidates profiles push_salt)

    approved = Enum.find(server_headers(), &(&1["t"] == "pair_approved"))
    assert server_errors(Map.delete(approved, "push"), schema) == []
  end

  # M62 §4.3: the rail's candidate is a second candidate shape, told apart by
  # `kind`; a host candidate has none.
  test "the schema refuses an iroh candidate that drifts from the format", %{schema: schema} do
    [ack] = Enum.filter(server_headers(), &iroh_candidate?/1)
    iroh = List.last(ack["candidates"])
    relay = %{"url" => "https://us1.relay.fermix.ai/", "quic_port" => 7842}

    for drifted <- [
          Map.put(iroh, "kind", "quic"),
          Map.put(iroh, "node_id", String.upcase(iroh["node_id"])),
          Map.put(iroh, "relays_rev", "374b4c8f"),
          Map.put(iroh, "relays", []),
          Map.put(iroh, "relays", List.duplicate(relay, 9)),
          Map.put(iroh, "relays", [Map.put(relay, "url", "http://us1.relay.fermix.ai/")]),
          Map.put(iroh, "relays", [Map.put(relay, "quic_port", 0)]),
          Map.delete(iroh, "relays_rev"),
          Map.delete(iroh, "kind"),
          Map.put(iroh, "addrs", []),
          Map.put(iroh, "addrs", ["fermix-vm.ts.net:4033"]),
          Map.put(iroh, "addrs", ["100.64.0.9"]),
          Map.put(iroh, "addrs", List.duplicate("100.64.0.9:4033", 9))
        ] do
      candidates = List.replace_at(ack["candidates"], -1, drifted)

      refute server_errors(Map.put(ack, "candidates", candidates), schema) == [],
             "an iroh candidate #{inspect(drifted)} was accepted"
    end

    # A desktop's route names where it may dial the server directly.
    hinted = Map.put(iroh, "addrs", ["100.101.102.103:4033", "[fd7a:115c:a1e0::9]:4033"])
    candidates = List.replace_at(ack["candidates"], -1, hinted)
    assert server_errors(Map.put(ack, "candidates", candidates), schema) == []
  end

  # M75 D14: the daemon announces its primary epoch on hello_ack and
  # pair_approved, and a phone names the highest it has seen on hello. Each is
  # optional in the schema, since a daemon or a phone older than the epoch
  # sends none, while this daemon's own codec requires its two.
  test "the schema publishes the primary epoch on both handshakes", %{schema: schema} do
    defs = schema["$defs"]
    epoch = %{"type" => "integer", "minimum" => 1, "maximum" => 18_446_744_073_709_551_615}

    for def <- ~w(hello hello_ack pair_approved) do
      assert Map.take(defs[def]["properties"]["primary_epoch"], ~w(type minimum maximum)) ==
               epoch,
             def

      refute "primary_epoch" in defs[def]["required"], def
    end

    for type <- ~w(hello_ack pair_approved) do
      goldens = Enum.filter(server_headers(), &(&1["t"] == type))
      assert goldens != [] and Enum.all?(goldens, &is_integer(&1["primary_epoch"])), type
      [golden | _rest] = goldens
      assert server_errors(Map.delete(golden, "primary_epoch"), schema) == []
      refute server_errors(Map.put(golden, "primary_epoch", 0), schema) == []
    end

    assert Enum.any?(client_headers(), &(&1["t"] == "hello" and &1["primary_epoch"] > 0))

    stale = Enum.find(server_headers(), &(&1["t"] == "error" and &1["code"] == "stale_primary"))
    assert stale["message"] =~ ~r/^This engine is at epoch \d+; you have seen epoch \d+: /
  end

  test "documentation tells a phone what to do with the primary epoch", %{protocol: protocol} do
    [_before, negotiation] = String.split(protocol, "## Envelope, ordering", parts: 2)
    [negotiation, _after] = String.split(negotiation, "## Client events", parts: 2)
    assert negotiation =~ "### Primary epoch"
    assert negotiation =~ "keeps the highest"
    assert negotiation =~ "stale primary"
    assert negotiation =~ "re-pair"

    [_before, errors] = String.split(protocol, "## Errors", parts: 2)
    [table, _after] = String.split(errors, "## Close codes", parts: 2)
    assert table =~ "| `stale_primary` |"
  end

  test "the schema refuses a relay list revision that is not 16 hex digits", %{schema: schema} do
    [hello] = Enum.filter(client_headers(), &Map.has_key?(&1, "relay_list_rev"))

    for rev <- ["374B4C8F103627F7", "374b4c8f", ""] do
      refute WireSchema.errors(
               Map.put(hello, "relay_list_rev", rev),
               WireSchema.ref("clientEvent"),
               schema
             ) == []
    end
  end

  test "the schema refuses what the daemon's bounds rule out", %{schema: schema} do
    candidate = %{"host" => "192.168.1.8", "interface" => "en0", "scope" => "lan"}
    crowded = Map.put(hello_ack_payload(), "candidates", List.duplicate(candidate, 17))
    refute server_errors(server_event("hello_ack", crowded), schema) == []

    refute server_errors(server_event("pair_denied", %{"reason" => "owner_denied"}), schema) == []
    refute server_errors(server_event("pair_denied", %{"reason" => "rate_limited"}), schema) == []

    preview = %{"in_reply_to" => 12, "url" => "https://e.com", "title" => "T"}
    long_site = Map.put(preview, "site", String.duplicate("é", 61))

    assert ["site: more than 120 bytes"] =
             server_errors(server_event("link_preview", long_site), schema)

    macs_row = %{
      "profile_id" => "main",
      "server_seq" => 3,
      "role" => "user",
      "text" => "hi",
      "ts" => "2026-09-27T09:00:00Z"
    }

    assert ["missing media_refs"] = server_errors(server_event("row", macs_row), schema)
    refute server_errors(server_event("text_done", text_done(false)), schema) == []
    assert server_errors(server_event("text_done", text_done(true)), schema) == []
  end

  # M87: a phone's call channel is published as the session speaks it: its
  # audio frame, the words a call ends with, and the call caps.
  test "the schema publishes a phone's call channel as the codec reads it", %{schema: schema} do
    defs = schema["$defs"]

    for def <- ~w(call_audio call_audio_to_phone) do
      assert defs[def]["x-raw-bytes"] == true, def
      assert defs[def]["x-max-raw-bytes"] == CallAudio.frame_bytes(), def
    end

    for def <- ~w(call_line call_line_to_phone), do: assert(defs[def]["x-raw-bytes"] == true)
    assert "playback_id" in defs["call_audio_to_phone"]["required"]
    assert "control_seq" in defs["call_attached"]["required"]

    # Both reasons are strings, as error.code is: a later primary may give one
    # this one does not, and a phone reads it rather than refusing the frame.
    # The values this primary sends are named in the description.
    close_rule = defs["call_close_to_phone"]
    assert close_rule["properties"]["reason"] == %{"type" => "string", "minLength" => 1}

    for reason <- @call_endings,
        do: assert(close_rule["description"] =~ "#{reason}:", reason)

    for reason <- @call_endings ++ ["quota", "", 7] do
      close = %{"call_id" => "c1", "reason" => reason}
      encoded? = match?({:ok, _frame}, Protocol.encode_server_frame("call_close", close, 1))
      assert encoded? == (server_errors(server_event("call_close", close), schema) == [])
      assert encoded? == (is_binary(reason) and reason != ""), inspect(reason)
    end

    caps_rule = defs["callCaps"]
    assert caps_rule["properties"]["reason"] == %{"type" => "string", "minLength" => 1}

    for reason <- @call_refusals,
        do: assert(caps_rule["description"] =~ "#{reason}:", reason)

    # This daemon always sends its epoch; the schema leaves it optional for older ones.
    ack = Map.put(hello_ack_payload(), "primary_epoch", 1)
    cases = [{true, nil}, {false, nil}, {false, ""}, {false, "quota"}]

    for {available?, reason} <- cases ++ Enum.map(@call_refusals, &{false, &1}) do
      payload = put_in(ack, ["caps", "call"], call_caps(available?, reason))
      encoded? = match?({:ok, _frame}, Protocol.encode_server_frame("hello_ack", payload, 1))
      assert encoded? == (server_errors(server_event("hello_ack", payload), schema) == [])
      assert encoded? == (available? or (is_binary(reason) and reason != "")), inspect(reason)
    end
  end

  # M87 Phase 2: a camera still rides call_frame, one JPEG of at most 60 KiB,
  # and caps.call says whether the primary takes them.
  test "the schema publishes a phone's camera frame as the codec reads it", %{schema: schema} do
    defs = schema["$defs"]
    frame = defs["call_frame"]

    assert frame["x-raw-bytes"] == true
    assert frame["x-max-raw-bytes"] == 60 * 1_024
    assert frame["x-raw-media-type"] == "image/jpeg"

    for field <- ~w(call_id width height captured_ms), do: assert(field in frame["required"])

    for side <- ~w(width height) do
      assert %{"type" => "integer", "minimum" => 1, "maximum" => 4_096} =
               frame["properties"][side]
    end

    assert %{"type" => "integer", "minimum" => 0} = frame["properties"]["captured_ms"]
    assert defs["callCaps"]["description"] =~ "camera_share"
  end

  # M97 §3.4: a hello may name the oldest version its sender speaks, and the
  # server serves the newest version both windows hold. The goldens carry a
  # computer's hello that names its oldest and the hello_ack that answers it,
  # whose window is the versions both engines speak; the schema reads
  # `min_protocol_v` as the codec does, beyond what a schema can compare.
  test "the schema and goldens publish a hello's oldest version and the hello_ack it is served",
       %{schema: schema, protocol: protocol} do
    hello_def = schema["$defs"]["hello"]
    refute "min_protocol_v" in hello_def["required"]
    assert %{"type" => "integer", "minimum" => 1} = hello_def["properties"]["min_protocol_v"]
    assert hello_def["properties"]["min_protocol_v"]["description"] =~ "at most protocol_v"

    [hello] = Enum.filter(client_headers(), &Map.has_key?(&1, "min_protocol_v"))
    assert hello["platform"] in ~w(macos linux)
    assert hello["v"] == Protocol.protocol_version()

    assert {:ok, {oldest, served}} =
             Protocol.negotiate_hello(
               hello["protocol_v"],
               hello["min_protocol_v"],
               Protocol.supported_version_range()
             )

    [ack] = Enum.filter(server_headers(), &get_in(&1, ["caps", "computer"]))
    assert {ack["v"], ack["min_version"], ack["max_version"]} == {served, oldest, served}

    for {named, taken?} <- [{1, true}, {hello["protocol_v"], true}, {0, false}, {"2", false}] do
      header = Map.put(hello, "min_protocol_v", named)
      decoded? = match?({:ok, _event}, Protocol.decode_client_frame(frame(header)))
      assert decoded? == taken?, inspect(named)
      assert decoded? == (client_errors(header, schema) == []), inspect(named)
    end

    # An oldest newer than the hello's own is the codec's to refuse.
    newer = Map.put(hello, "min_protocol_v", hello["protocol_v"] + 1)

    assert {:error, {:invalid_field, "min_protocol_v"}} =
             Protocol.decode_client_frame(frame(newer))

    assert protocol =~ "**An engine's hello names its window**"
    assert protocol =~ "`min_protocol_v`"
    assert protocol =~ "the versions both engines speak"
  end

  # M97 §3.2, §5.3: a desktop names its system on hello, its hello_ack says
  # which of a computer's own events the server takes, and its offers travel
  # as one chunked payload whose rev is its own. The schema reads each as the
  # codec does.
  test "the schema publishes a computer's own record as the codec reads it",
       %{schema: schema, protocol: protocol} do
    [hello] = Enum.filter(client_headers(), &(&1["t"] == "hello" and &1["platform"]))
    refute "platform" in schema["$defs"]["hello"]["required"]

    for platform <- ~w(macos linux windows ios) do
      header = Map.put(hello, "platform", platform)
      decoded? = match?({:ok, _event}, Protocol.decode_client_frame(frame(header)))
      assert decoded? == (client_errors(header, schema) == []), platform
      assert decoded? == platform in ~w(macos linux), platform
    end

    # M97 §19.3: a desktop's hello says it applies the rule that a setting's
    # id names its machine; a later desktop may name more, which is ignored.
    assert hello["caps"]["computer"]["machine_settings"] == true

    for {caps, taken?} <- [
          {%{"computer" => %{"machine_settings" => true}}, true},
          {%{"computer" => %{"machine_settings" => false, "later" => 1}}, true},
          {%{}, true},
          {%{"computer" => %{"machine_settings" => "yes"}}, false},
          {%{"computer" => "yes"}, false},
          {"yes", false}
        ] do
      header = Map.put(hello, "caps", caps)
      decoded? = match?({:ok, _event}, Protocol.decode_client_frame(frame(header)))
      assert decoded? == (client_errors(header, schema) == []), inspect(caps)
      assert decoded? == taken?, inspect(caps)
    end

    [ack] = Enum.filter(server_headers(), &get_in(&1, ["caps", "computer"]))

    assert ack["caps"]["computer"] == %{
             "v" => 1,
             "offers" => true,
             "link_path" => true,
             "invoke" => true,
             "machine_settings" => true,
             "standing" => "behind",
             "versions" => %{"engine" => "4.12.3", "companion" => [6, 7], "management" => [1, 2]}
           }

    versions = ack["caps"]["computer"]["versions"]

    taken = [
      ack["caps"]["computer"],
      %{"v" => 1},
      %{"v" => 2, "link_path" => false, "x" => 1},
      %{"v" => 1, "standing" => "settings_only"}
    ]

    refused = [
      %{"v" => 0},
      %{"v" => "1"},
      %{"offers" => true},
      %{"v" => 1, "link_path" => "on"},
      %{"v" => 1, "machine_settings" => "on"},
      %{"v" => 1, "standing" => "stale"},
      %{"v" => 1, "versions" => Map.delete(versions, "engine")},
      %{"v" => 1, "versions" => %{versions | "companion" => [7]}},
      %{"v" => 1, "versions" => %{versions | "management" => [0, 2]}}
    ]

    for computer <- taken ++ refused ++ [[]] do
      payload = ack |> Map.drop(~w(v t seq)) |> put_in(["caps", "computer"], computer)
      encoded? = match?({:ok, _frame}, encode_at(ack, "hello_ack", payload))
      assert encoded? == (server_errors(server_event("hello_ack", payload), schema) == [])
      assert encoded? == computer in taken, inspect(computer)
    end

    [%{"header" => header, "bytes_b64" => tail}] =
      Enum.filter(jsonl(@client_binary_fixtures), &(&1["header"]["t"] == "offers"))

    payload = Base.decode64!(tail)
    assert {:ok, [_offer | _more] = offers} = Offers.decode(payload)
    assert Offers.rev(payload) == header["rev"]
    # The folders files and commands reach there, as the documented row says.
    assert [_root | _more] = FilesOffer.roots(offers)
    assert protocol =~ "| `roots?` |"
    assert %{home: "/" <> _home} = Enum.find(offers, &(&1.id == "files"))
    assert protocol =~ "| `home?` |"

    for rev <- ["0F1E2D3C4B5A6978", "0f1e2d3c", "0f1e2d3c4b5a69780"] do
      drifted = Map.put(header, "rev", rev)
      refute match?({:ok, _event}, Protocol.decode_client_frame(frame(drifted, payload))), rev
      refute client_errors(drifted, schema) == [], rev
    end

    for path <- ~w(direct relay tailnet) do
      header = %{"v" => 2, "t" => "link_path", "seq" => 3, "path" => path}
      decoded? = match?({:ok, _event}, Protocol.decode_client_frame(frame(header)))
      assert decoded? == (client_errors(header, schema) == []), path
      assert decoded? == path in ~w(direct relay), path
    end
  end

  # M97 §6.1: the invocation is one table either way, so every header is read
  # as a computer's (decoded) and as a server's (encoded), and the schema
  # takes exactly what both take.
  # M97 §3.1, §7.5: a computer's join. The codec and the schema refuse the
  # same frames, the denial reasons are the ones the codec takes, and the
  # six digits are documented under a label that is not a pairing's.
  test "the schema publishes a computer's join as the codec reads it",
       %{schema: schema, protocol: protocol} do
    [request | _more] = Enum.filter(client_headers(), &(&1["t"] == "join_request"))

    for platform <- ~w(macos linux android) do
      header = Map.put(request, "platform", platform)
      decoded? = match?({:ok, _event}, Protocol.decode_client_frame(frame(header)))
      assert decoded? == (client_errors(header, schema) == []), platform
      assert decoded? == platform in ~w(macos linux), platform
    end

    refute client_errors(Map.delete(request, "host"), schema) == []

    reasons = schema["$defs"]["join_denied"]["properties"]["reason"]["enum"]
    assert reasons == ~w(denied timeout cancelled)

    for reason <- reasons ++ ["attestation"] do
      event = server_event("join_denied", %{"reason" => reason})
      payload = %{"reason" => reason}
      built? = match?({:ok, _frame}, Protocol.encode_server_frame("join_denied", payload, 1))
      assert built? == (server_errors(event, schema) == []), reason
      assert built? == reason in reasons, reason
    end

    [approved | _more] = Enum.filter(server_headers(), &(&1["t"] == "join_approved"))
    refute server_errors(Map.delete(approved, "primary"), schema) == []

    assert protocol =~ ~s(data: "fermix-computer-sas-v1")
    assert protocol =~ ~s(data: "fermix-mobile-sas-v1")
    assert protocol =~ "`enrollment_purpose`"
    assert protocol =~ "(`join <reason>`)"
  end

  test "the schema publishes the invocation as the codec reads it", %{schema: schema} do
    open = invoke_golden(&(&1["t"] == "invoke_open" and is_map(&1["part"])))
    part = invoke_golden(&(&1["t"] == "invoke_part"))
    cancel = invoke_golden(&(&1["t"] == "invoke_cancel"))
    status = invoke_golden(&(&1["t"] == "invoke_status"))
    largest = Outcome.max_part_bytes()

    taken = [
      open,
      part,
      cancel,
      status,
      Map.put(open, "deadline_ms", 0),
      Map.put(open, "deadline_ms", 900_000),
      open |> Map.drop(~w(turn part)) |> Map.put("origin", "computer"),
      put_in(open, ["part", "size_bytes"], largest),
      Map.put(open, "capability", "a" <> String.duplicate("b", 31)),
      Map.put(part, "size_bytes", largest),
      Map.put(open, "z", "deflate")
    ]

    drifted = [
      Map.put(open, "z", "gzip"),
      Map.put(open, "capability", "Files"),
      Map.put(open, "capability", "a" <> String.duplicate("b", 32)),
      Map.put(open, "op", "Write"),
      Map.put(open, "op", String.duplicate("w", 65)),
      Map.put(open, "deadline_ms", 900_001),
      Map.put(open, "deadline_ms", -1),
      Map.put(open, "epoch", 0),
      Map.put(open, "origin", "phone"),
      Map.put(open, "id", ""),
      Map.delete(open, "last"),
      Map.update!(open, "turn", &Map.delete(&1, "tool_call_id")),
      put_in(open, ["turn", "session_id"], String.duplicate("s", 129)),
      put_in(open, ["part", "size_bytes"], largest + 1),
      put_in(open, ["part", "size_bytes"], 0),
      put_in(open, ["part", "sha256"], "abc"),
      put_in(open, ["part", "mime"], "text plain"),
      Map.put(part, "size_bytes", 0),
      Map.put(part, "size_bytes", largest + 1),
      Map.delete(part, "size_bytes"),
      Map.put(cancel, "id", "-inv"),
      Map.delete(status, "id"),
      Map.delete(cancel, "capability"),
      Map.delete(status, "op"),
      Map.put(status, "op", "Glob")
    ]

    for header <- taken ++ drifted do
      assert invoke_read?(header, schema) == header in taken, inspect(header)
    end
  end

  # Which field rides with which status is the answer's reader's rule
  # (`Outcome.from_wire/2`), not the codec's: the codec takes a refusal on an
  # `ok`, the reader refuses it, and so does the schema.
  test "the schema publishes an invocation's answer as the codec and its reader read it",
       %{schema: schema} do
    result = invoke_golden(&(&1["t"] == "invoke_result" and is_map(&1["part"])))
    refused = invoke_golden(&(&1["t"] == "invoke_result" and &1["status"] == "refused"))
    lost = "Fermix on this computer stopped while it ran."

    taken = [
      result,
      refused,
      result |> Map.drop(~w(receipt part)) |> Map.put("status", "unknown"),
      result |> Map.drop(["part"]) |> Map.merge(%{"status" => "unknown", "message" => lost}),
      Map.merge(result, %{"status" => "failed", "message" => "No such file."}),
      Map.put(result, "status", "timed_out")
    ]

    packed = Map.put(result, "z", "deflate")
    assert invoke_read?(packed, schema)

    assert {:ok, _outcome} = Outcome.from_wire(Map.drop(packed, ~w(v t seq)), :zlib.zip("{}"))

    drifted = [
      Map.put(result, "z", "gzip"),
      Map.put(result, "status", "lost"),
      Map.put(refused, "refusal", "asleep"),
      Map.put(result, "duration_ms", -1),
      Map.put(refused, "message", String.duplicate("m", 513)),
      put_in(result, ["receipt", "at"], "2026-11-10T11:14:07+02:00"),
      put_in(result, ["receipt", "at"], "yesterday"),
      put_in(result, ["receipt", "target"], String.duplicate("t", 257)),
      Map.update!(result, "receipt", &Map.delete(&1, "target")),
      put_in(result, ["part", "size_bytes"], 0)
    ]

    for header <- taken ++ drifted do
      assert invoke_read?(header, schema) == header in taken, inspect(header)
    end

    for header <- taken do
      assert {:ok, _outcome} = Outcome.from_wire(Map.drop(header, ~w(v t seq)), "{}")
    end

    unreadable = [
      Map.put(result, "refusal", "busy"),
      Map.put(result, "message", "Done."),
      Map.merge(result, %{"status" => "cancelled", "message" => "Stopped."}),
      Map.merge(result, %{"status" => "failed", "message" => "No such file.", "refusal" => "off"}),
      Map.put(result, "status", "failed"),
      Map.delete(refused, "refusal"),
      Map.delete(refused, "message")
    ]

    for header <- unreadable do
      assert invoke_codec?(header), inspect(header)
      assert {:error, _reason} = Outcome.from_wire(Map.drop(header, ~w(v t seq)), "{}")
      refute client_errors(header, schema) == [], inspect(header)
      refute server_errors(header, schema) == [], inspect(header)
    end
  end

  test "the invocation's words and bounds are the computer record's own", %{schema: schema} do
    defs = schema["$defs"]
    words = fn atoms -> Enum.map(atoms, &Atom.to_string/1) end

    assert defs["invoke_result"]["properties"]["status"]["enum"] == words.(Outcome.statuses())
    assert defs["invoke_result"]["properties"]["refusal"]["enum"] == words.(Outcome.refusals())
    assert defs["invoke_open"]["properties"]["origin"]["enum"] == words.(Origin.wire_origins())
    assert defs["invokePart"]["properties"]["size_bytes"]["maximum"] == Outcome.max_part_bytes()
    assert defs["invoke_part"]["properties"]["size_bytes"]["maximum"] == Outcome.max_part_bytes()
    assert defs["invoke_part"]["x-max-part-bytes"] == Outcome.max_part_bytes()
    assert {:ok, Outcome.max_result_bytes()} == Chunks.bound("invoke_result")

    # The receipt-only answer in the fixtures is read as one.
    [{header, payload}] =
      for %{"header" => %{"t" => "invoke_result"} = header, "bytes_b64" => tail} <-
            jsonl(@client_binary_fixtures),
          Base.decode64!(tail) == Outcome.receipt_only_payload(),
          do: {header, Base.decode64!(tail)}

    assert {:ok, %Outcome{receipt_only: true, receipt: %{target: _target}}} =
             Outcome.from_wire(Map.drop(header, ~w(v t seq)), payload)
  end

  # A computer sends an invocation's events only to a server whose hello_ack
  # takes them, and the flag that says so is a boolean.
  test "caps.computer.invoke is a boolean the codec and the schema read alike",
       %{schema: schema} do
    [ack] = Enum.filter(server_headers(), &get_in(&1, ["caps", "computer"]))
    assert ack["caps"]["computer"]["invoke"] == true

    for {flag, taken?} <- [{true, true}, {false, true}, {"yes", false}, {1, false}] do
      payload = ack |> Map.drop(~w(v t seq)) |> put_in(["caps", "computer", "invoke"], flag)
      encoded? = match?({:ok, _frame}, encode_at(ack, "hello_ack", payload))
      assert encoded? == (server_errors(server_event("hello_ack", payload), schema) == [])
      assert encoded? == taken?, inspect(flag)
    end
  end

  # M89 §06: a phone sends a trip event on its list channel only when its
  # hello_ack says this primary serves trips there, and the flag is a boolean.
  test "caps.trips is a boolean the codec and the schema read alike", %{schema: schema} do
    [ack] = Enum.filter(server_headers(), &(get_in(&1, ["caps", "trips"]) != nil))
    assert %{"lists" => true, "trips" => true} = ack["caps"]

    for {flag, taken?} <- [{true, true}, {false, true}, {"yes", false}, {1, false}] do
      payload = ack |> Map.drop(~w(v t seq)) |> put_in(["caps", "trips"], flag)
      encoded? = match?({:ok, _frame}, encode_at(ack, "hello_ack", payload))
      # Read at the golden's own version, as the codec encodes it: a phone's
      # push list at 3 names fcm, which 2 does not have (M99 §14).
      event = Map.merge(payload, %{"v" => ack["v"], "t" => "hello_ack", "seq" => 1})
      assert encoded? == (server_errors(event, schema) == [])
      assert encoded? == taken?, inspect(flag)
    end
  end

  test "caps.dictation is a boolean the codec and the schema read alike", %{schema: schema} do
    [ack] = Enum.filter(server_headers(), &(get_in(&1, ["caps", "dictation"]) != nil))
    assert %{"lists" => true, "trips" => true, "dictation" => true} = ack["caps"]

    for {flag, taken?} <- [{true, true}, {false, true}, {"yes", false}, {1, false}] do
      payload = ack |> Map.drop(~w(v t seq)) |> put_in(["caps", "dictation"], flag)
      encoded? = match?({:ok, _frame}, encode_at(ack, "hello_ack", payload))
      event = Map.merge(payload, %{"v" => ack["v"], "t" => "hello_ack", "seq" => 1})
      assert encoded? == (server_errors(event, schema) == [])
      assert encoded? == taken?, inspect(flag)
    end
  end

  test "documentation tells a phone how it dictates on its list channel", %{protocol: protocol} do
    [_before, section] = String.split(protocol, "## Dictation on a phone", parts: 2)
    [section, _after] = String.split(section, "\n## ", parts: 2)
    flat = String.replace(section, ~r/\s+/, " ")

    for words <- ["`caps.dictation: true`", "companion 9", "`dictation_start`", "*Dictation*"] do
      assert flat =~ words, "Dictation on a phone does not say #{words}"
    end
  end

  test "documentation tells a phone how its list channel carries trips", %{protocol: protocol} do
    [_before, section] = String.split(protocol, "## Trips on a phone", parts: 2)
    [section, _after] = String.split(section, "\n## ", parts: 2)
    flat = String.replace(section, ~r/\s+/, " ")

    for words <- [
          "`caps.trips: true`",
          "companion 8",
          "`made_via: \"phone\"`",
          "A `client_msg_id` names one edit of any kind",
          "pulled the trips index",
          "1,000"
        ] do
      assert flat =~ words, "Trips on a phone does not say #{words}"
    end
  end

  test "documentation tells a computer how an invocation runs", %{protocol: protocol} do
    [_before, section] = String.split(protocol, "### Invocations", parts: 2)
    [section, _after] = String.split(section, "\n### ", parts: 2)

    words =
      ~w(caps.computer.invoke size_bytes receipt_only device/invocations/ interrupted) ++
        Enum.map(Outcome.statuses() ++ Outcome.refusals(), &"`#{&1}`")

    for word <- words, do: assert(section =~ word, word)

    for bound <- [
          "1 MiB",
          "4 MiB",
          "20 MiB",
          "64 MiB",
          "900,000",
          "256 KiB",
          "at most 8",
          "32 waiting",
          "10 minutes",
          "32 MiB",
          "7 days",
          "2,000",
          "The upload did not arrive whole."
        ],
        do: assert(section =~ bound, bound)
  end

  # The golden invocation header `pick` finds, in either direction.
  defp invoke_golden(pick) do
    header = Enum.find(client_headers() ++ server_headers(), pick)
    assert is_map(header), "no invocation golden matches"
    header
  end

  # Whether the codec and the schema read `header`, which they must agree on.
  defp invoke_read?(header, schema) do
    read? = invoke_codec?(header)
    assert read? == (client_errors(header, schema) == []), inspect(header)
    assert read? == (server_errors(header, schema) == []), inspect(header)
    read?
  end

  # Whether the codec reads `header` both ways: a computer decoding it and a
  # server encoding it, which must agree.
  defp invoke_codec?(header) do
    bytes = if header["t"] in ~w(invoke_cancel invoke_status), do: <<>>, else: "{}"
    fields = Map.drop(header, ~w(v t seq))
    decoded? = match?({:ok, _event}, Protocol.decode_client_frame(frame(header, bytes)))

    encoded? =
      match?({:ok, _frame}, Protocol.encode_server_frame(header["t"], fields, 1, bytes))

    assert decoded? == encoded?, "the two directions read #{inspect(header)} apart"
    decoded?
  end

  test "documentation tells a phone how a call runs on its session", %{protocol: protocol} do
    [_before, section] = String.split(protocol, "## Calls from the phone", parts: 2)
    [section, _after] = String.split(section, "\n## ", parts: 2)

    for word <-
          ~w(call_open call_attached control_seq playback_id playback_progress caps.call
             call_frame camera camera_share) do
      assert section =~ word, "Calls from the phone does not name #{word}"
    end

    for reason <- @call_endings ++ @call_refusals do
      assert section =~ "`#{reason}`", "Calls from the phone does not name #{reason}"
    end

    for bound <- ["20 s", "300 ms", "1 s", "5 s", "1.5 s"], do: assert(section =~ bound, bound)
  end

  # FEAT-5: the pairing link is the one thing a phone reads before it has a
  # session, so its format is exported, and pinned to what the daemon builds.
  describe "the pairing link" do
    # M62 §4.2: one golden link from a daemon whose remote reach is not ready,
    # one from a daemon whose reach is, carrying its route.
    test "the golden links decode to their fields, which the schema accepts", %{schema: schema} do
      links = jsonl(@pairing_links)
      assert Enum.map(links, &Map.has_key?(&1["query"], "iroh")) == [false, true]

      for %{"uri" => uri, "query" => query} <- links do
        assert String.starts_with?(uri, schema["$defs"]["pairingLink"]["x-uri-prefix"])
        assert %URI{scheme: "fermix", host: "pair", query: raw} = URI.parse(uri)
        assert URI.decode_query(raw) == query
        assert WireSchema.errors(query, WireSchema.ref("pairingLink"), schema) == []
        assert byte_size(Base.decode64!(query["gateway_pk"])) == 32
        assert byte_size(Base.decode64!(query["secret"])) == 32
        assert byte_size(Base.decode16!(query["tls_fp"], case: :lower)) == 32
      end
    end

    test "the daemon builds exactly the golden links from their fields", %{schema: schema} do
      for %{"uri" => golden, "query" => query} <- jsonl(@pairing_links) do
        assert {:ok, %{uri: uri}} = Management.begin_pairing(pairing_opts(query))
        assert uri == golden

        live = uri |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
        assert WireSchema.errors(live, WireSchema.ref("pairingLink"), schema) == []
      end
    end

    test "the route a link carries is the shipped relay list, at most eight relays" do
      [_lan_only, %{"query" => query}] = jsonl(@pairing_links)
      current = Relays.current()

      assert query["relays_rev"] == current.id
      assert query["relays"] == compact_relays(Relays.to_wire(current.relays))
    end

    test "the schema refuses a route that drifts from the format", %{schema: schema} do
      [_lan_only, %{"query" => query}] = jsonl(@pairing_links)
      nine = Enum.map_join(1..9, ",", &"r#{&1}.relay.fermix.ai:7842")

      for {field, value} <- [
            {"iroh", String.upcase(query["iroh"])},
            {"iroh", "abc"},
            {"relays", ""},
            {"relays", "https://us1.relay.fermix.ai/"},
            {"relays", "us1.relay.fermix.ai"},
            {"relays", nine},
            {"relays_rev", "374b4c8f"}
          ] do
        refute WireSchema.errors(
                 Map.put(query, field, value),
                 WireSchema.ref("pairingLink"),
                 schema
               ) ==
                 [],
               "a pairing link with #{field}=#{value} was accepted"
      end

      # The three come together or not at all.
      for field <- ~w(iroh relays relays_rev) do
        refute WireSchema.errors(Map.delete(query, field), WireSchema.ref("pairingLink"), schema) ==
                 [],
               "a pairing link without #{field} was accepted"
      end
    end

    # A link names the platforms its daemon pairs, so a phone of another
    # kind says so before it connects. A daemon from before iPhones paired
    # named none, and its link is still one a phone reads.
    test "a link names the phones its daemon pairs, and an older link names none", %{
      schema: schema
    } do
      for %{"query" => query} <- jsonl(@pairing_links) do
        assert query["phones"] == Enum.join(Attestation.platforms(), ",")
        assert query["phones"] == "android,ios"

        assert WireSchema.errors(
                 Map.delete(query, "phones"),
                 WireSchema.ref("pairingLink"),
                 schema
               ) ==
                 []

        for unreadable <- ["", "android,", "Android", "android ios", ",ios"] do
          refute WireSchema.errors(
                   Map.put(query, "phones", unreadable),
                   WireSchema.ref("pairingLink"),
                   schema
                 ) == []
        end
      end
    end

    test "the schema refuses a link that drifts from the format", %{schema: schema} do
      [%{"query" => query}, _with_route] = jsonl(@pairing_links)

      for {field, value} <- [
            {"v", "1"},
            {"v", "3"},
            {"profile", ""},
            {"candidates", "not json"},
            {"candidates", ~s({"host":"x"})},
            {"candidates", Jason.encode!(List.duplicate("192.168.1.8", 17))},
            {"tls_fp", String.upcase(query["tls_fp"])},
            {"gateway_pk", String.replace(query["gateway_pk"], "+", "-")},
            {"secret", String.trim_trailing(query["secret"], "=")},
            {"port", "0"}
          ] do
        refute WireSchema.errors(
                 Map.put(query, field, value),
                 WireSchema.ref("pairingLink"),
                 schema
               ) ==
                 [],
               "a pairing link with #{field}=#{value} was accepted"
      end

      refute WireSchema.errors(
               Map.delete(query, "profile"),
               WireSchema.ref("pairingLink"),
               schema
             ) ==
               [],
             "a pairing link with no profile was accepted"
    end
  end

  test "/healthz answers the protocol version this daemon serves", %{protocol: protocol} do
    conn = Router.call(Plug.Test.conn(:get, "/healthz"), Router.init([]))

    assert Jason.decode!(conn.resp_body) == %{
             "fermix" => "mobile",
             "v" => Protocol.protocol_version()
           }

    assert protocol =~ ~s({"fermix":"mobile","v":)
  end

  test "documentation records every close code the daemon sends", %{protocol: protocol} do
    for code <- ~w(1000 1002 1003 1008 1009 1011 4001 4003) do
      assert protocol =~ "| `#{code}` |", "PROTOCOL.md has no close-code row for #{code}"
    end
  end

  # D1(d): a phone branches on error.code, so every word the socket gives a
  # typed refusal is published, not only the ones someone remembered.
  test "documentation names every typed refusal code the socket sends", %{protocol: protocol} do
    [_before, errors] = String.split(protocol, "## Errors", parts: 2)
    [table, _after] = String.split(errors, "## Close codes", parts: 2)

    for code <- Session.typed_refusals() ++ ["media_fetch_backlog_full"] do
      assert table =~ "`#{code}`", "PROTOCOL.md's Errors table has no code #{code}"
    end
  end

  # approval_resolved reaches only the connections open when a card ends, so
  # a phone that was away learns of it only by the card not coming back.
  test "documentation tells a phone to drop the cards not sent after hello_ack", %{
    protocol: protocol
  } do
    [_before, approvals] = String.split(protocol, "## Approvals", parts: 2)
    assert approvals =~ "When `hello_ack` arrives, a client drops every card it shows"
  end

  # M106 §8, §11.1 (stage S6): a card Fermix asks in the app with no turn
  # goes to the phones and the Mac, a heal's (`job_change`) is kept in the
  # home's record and sent again after every hello_ack, a restart too, and
  # an approval's push lives as long as its card. No field and no version
  # moved for it: only what the document says is true now.
  test "documentation says what an approval asked in the app is, and how long its push lives",
       %{protocol: protocol} do
    [_before, approvals] = String.split(protocol, "## Approvals", parts: 2)
    [approvals | _rest] = String.split(approvals, "\n## ", parts: 2)
    approvals = String.replace(approvals, ~r/\s+/, " ")
    squashed = String.replace(protocol, ~r/\s+/, " ")

    assert approvals =~ "Its `kind` is `sandbox`, `soul`, `job_change` or `skill`"
    assert approvals =~ "goes to the phones and the Mac alike, is answered from either"
    assert approvals =~ "is kept in the home's record, not in memory, and lives up to seven days"
    assert approvals =~ "sent again after every `hello_ack` while it waits, after a restart too"
    refute approvals =~ "Its `kind` is `sandbox` or `soul`."

    assert squashed =~
             "for an approval, as long as the card itself lives, at most a day, since an " <>
               "alert after the approval ended is noise"

    refute squashed =~ "300 (five minutes) for an approval"
  end

  # The third answer and the skill proposal's card: an optional field and a
  # kind, with no version and no capability, so a phone that reads neither
  # loses nothing (it shows Approve and Deny, and draws the kind as any card).
  test "documentation says what always_command and a skill card are", %{protocol: protocol} do
    [_before, approvals] = String.split(protocol, "## Approvals", parts: 2)
    [approvals | _rest] = String.split(approvals, "\n## ", parts: 2)
    approvals = String.replace(approvals, ~r/\s+/, " ")

    assert approvals =~ "carries its route as `always_command`, a route as the other two are"
    assert approvals =~ "A card without the field offers Approve and Deny alone"
    assert approvals =~ "The field needs no version and no capability"

    assert approvals =~
             "a skill proposal (`kind` `skill`, whose `text` is a question that names the skill"

    assert approvals =~ "sent again after every `hello_ack` while the proposal waits"
    assert approvals =~ "`ttl_s` is no deadline: every offer carries 1,296,000"
    assert approvals =~ "Its routes are `/skills approve TOKEN` and `/skills deny TOKEN`"

    assert approvals =~
             "A `skill` card sends none: its row's push is the proposal's one notification"
  end

  # An answer that only repeats how a card ended names the card on its row:
  # an optional field with no version and no capability, so a phone that does
  # not read it draws the row as before. Goldens carry it on a live row, a
  # text_done and a history message, each naming a golden card that a golden
  # approval_resolved ends, in words that repeat that end. No phone is pushed
  # for such a row.
  test "documentation and goldens say what a reply that echoes a card's end is", %{
    protocol: protocol
  } do
    [_before, approvals] = String.split(protocol, "## Approvals", parts: 2)
    [approvals | _rest] = String.split(approvals, "\n## ", parts: 2)
    approvals = String.replace(approvals, ~r/\s+/, " ")

    assert approvals =~ "carry `echoes_approval`: the card's `approval_id`"
    assert approvals =~ "never its token"
    assert approvals =~ "the `approval_id` its `approval_resolved` carried"
    assert approvals =~ "receives that end before the row or `text_done` that echoes the card"
    assert approvals =~ "never draws the row and then takes it away"

    assert approvals =~
             "On a phone that order rests on the daemon being one node: the answer's " <>
               "resolution (`Approvals.resolve`) is a call that returns only after it has " <>
               "cast the end to the registry that relays events to the phones (`DeviceRegistry`)"

    assert approvals =~
             "cast to that registry after the call returns, from another process, so the " <>
               "registry relays the end first, and the phone's session sends the two on one " <>
               "lane in the order it was handed them"

    assert approvals =~ "A reply whose card's end the daemon could not announce names no card"

    assert approvals =~
             "A client may hide a row whose `echoes_approval` names a card it holds ended, " <>
               "with one exception: a card that carried `always_command` and ended " <>
               "`approved` through an answer this client did not send"

    assert approvals =~
             "That client draws the row, because the reply may be the only place it learns " <>
               "the question is switched off"

    assert approvals =~
             "an Always allow and a plain approval both end such a card `approved`, and " <>
               "only the reply, `Approved. Fermix will not ask this again.`, tells them apart"

    assert approvals =~
             "A client that sent the answer itself knows which one it sent, and may hide the row"

    refute approvals =~ "says what the row says"

    assert approvals =~
             "A client that hides such a row hides it whenever that becomes true, whichever " <>
               "of the two it got first: a row it holds before the card's end shows only " <>
               "until the end arrives"

    assert approvals =~
             "leaves it out of everything it derives from rows: the chat list's last line, " <>
               "the unread count and a notification's words"

    assert approvals =~ "no client refuses one"
    assert approvals =~ "says more than the card's end"
    assert approvals =~ "`echoes_approval` needs no version and no capability"

    # No phone is pushed for such a row, as the push section says too.
    assert approvals =~
             "No phone is pushed for a row that carries it (see *Push notifications*): the " <>
               "owner gave the answer, and a phone gets the row when it next connects"

    [_before, push] = String.split(protocol, "## Push notifications\n", parts: 2)

    assert String.replace(push, ~r/\s+/, " ") =~
             "A row that carries `echoes_approval`, a reply that only repeats how an approval " <>
               "card ended (see *Approvals*), pushes nobody either"

    for {_end, echoes} <- @echoes_by_end, echo <- echoes, do: assert(approvals =~ "`#{echo}`")

    headers = server_headers()
    cards = for %{"t" => "approval", "approval_id" => id} <- headers, do: id

    ends =
      for %{"t" => "approval_resolved", "approval_id" => id, "outcome" => outcome} <- headers,
          reduce: %{},
          do: (acc -> Map.update(acc, id, [outcome], &[outcome | &1]))

    live = for %{"t" => t, "echoes_approval" => id, "text" => text} <- headers, do: {t, id, text}

    paged =
      for %{"t" => "history_page", "messages" => messages} <- headers,
          %{"echoes_approval" => id, "content" => text} <- messages,
          do: {id, text}

    assert Enum.sort(Enum.uniq(Enum.map(live, &elem(&1, 0)))) == ["row", "text_done"]
    assert paged != [], "no golden history message echoes a card"

    echoes = Enum.map(live, fn {_t, id, text} -> {id, text} end) ++ paged
    assert Enum.flat_map(echoes, fn {id, text} -> echo_problems(id, text, cards, ends) end) == []

    # The goldens show both kinds of echo: a plain question waiting in its
    # call, denied, and a question that offers Always allow, answered so.
    offers =
      for %{"t" => "approval", "approval_id" => id} = card <- headers,
          into: %{},
          do: {id, Map.has_key?(card, "always_command")}

    shown = for {id, text} <- echoes, do: {Map.fetch!(offers, id), text}
    assert {false, "Denied."} in shown
    assert {true, "Approved. Fermix will not ask this again."} in shown
  end

  # The user's row that answered a card carries it on its history message
  # (the goldens are held to the cards by the companion's contract test).
  test "documentation says how a phone learns what a row answered", %{protocol: protocol} do
    [_before, approvals] = String.split(protocol, "## Approvals", parts: 2)
    [approvals | _rest] = String.split(approvals, "\n## ", parts: 2)
    approvals = String.replace(approvals, ~r/\s+/, " ")

    assert approvals =~ "its `history_page` message carries `answers_approval`"
    assert approvals =~ "The token is not in it"
    assert approvals =~ "a phone reads it with its next `history_pull` that covers the row"
    assert approvals =~ "`answers_approval` needs no version and no capability"

    for header <- server_headers(), header["t"] == "row" do
      refute Map.has_key?(header, "answers_approval"), "a golden row carries what it answered"
    end
  end

  # What is wrong with a golden reply that echoes card `id` in `text`: no
  # golden card, no golden end, or words that do not repeat its end.
  defp echo_problems(id, text, cards, ends) do
    outcomes = Map.get(ends, id, [])
    card = if id in cards, do: [], else: ["#{id} echoes no golden card"]

    ended =
      if outcomes == [], do: ["#{id} echoes a card no golden approval_resolved ends"], else: []

    words =
      for outcome <- outcomes,
          text not in Map.get(@echoes_by_end, outcome, []),
          do: "#{inspect(text)} does not repeat how #{id} ended, #{outcome}"

    card ++ ended ++ words
  end

  test "documentation has a table row for every catalog event", %{protocol: protocol} do
    for type <- Protocol.client_events() ++ Protocol.server_events() do
      assert protocol =~ "| `#{type}` |", "PROTOCOL.md has no table row for #{type}"
    end

    for heading <- ["## Continuation frames", "## Pairing link", "## Approvals", "## Errors"] do
      assert protocol =~ heading
    end

    assert protocol =~ "fermix://pair?"
    assert protocol =~ "1 MiB"
  end

  test "documentation records the locked transport contract", %{protocol: protocol} do
    assert protocol =~ "FXM1"
    assert protocol =~ "32-bit unsigned big-endian"
    assert protocol =~ "60 KiB"
    assert protocol =~ "N/N-1"
    assert protocol =~ "IKpsk2"
    assert protocol =~ "approve_command"
    assert protocol =~ "deny_command"
    assert protocol =~ "preserving that direction's current transport nonce"
    refute protocol =~ "resetting that direction's transport nonce"
    assert protocol =~ "closes and reconnects"
    assert protocol =~ "never performs a unilateral time-based rekey"
  end

  test "documentation records the push payload the extension has to reproduce", %{
    protocol: protocol
  } do
    assert protocol =~ "fermix-push-v1"
    assert protocol =~ "HKDF-SHA256"
    assert protocol =~ "apns_key_salt"
    assert protocol =~ "mutable-content"
    assert protocol =~ "ciphertext||tag"
    assert protocol =~ "push_vectors.json"
    assert File.exists?(Path.join(@priv_dir, "push_vectors.json"))
  end

  # NOTIFY_ON_ACKNOWLEDGEMENT: who is pushed is decided by what each phone's
  # connection acknowledged, in two steps, and an app acknowledges a row only
  # once it announced it, which the vendored words must say.
  test "documentation records who is pushed: by acknowledgement, in two steps",
       %{protocol: protocol} do
    [_before, push] = String.split(protocol, "## Push notifications\n", parts: 2)
    push = String.replace(push, ~r/\s+/, " ")

    for words <- [
          "decided once more 5 s after the first decision",
          "A phone pushed in the first step is not decided again",
          "A phone acknowledges a row only once it has announced it",
          "never on receipt alone",
          "while that row is less than a day old",
          "A row written while the phone channel is switched off is pushed to nobody, then or later",
          "an approval push names its card by `approval_id`",
          "or an approval it already announced"
        ] do
      assert push =~ words, words
    end

    refute push =~ "not connected for the profile at that moment"

    assert protocol =~
             "| `ack` | `server_seq` | cumulative cursor of the rows this connection has announced"
  end

  # M99 §14: what an Android app needs to receive a push through the relay, in
  # the words it vendors, beside the vectors it is held to.
  test "documentation records the push through the relay an Android app has to receive",
       %{protocol: protocol} do
    [_before, section] = String.split(protocol, "## Push notifications\n", parts: 2)
    [section, _after] = String.split(section, "\n## ", parts: 2)

    assert protocol =~ "**Protocol 3: push through the relay.**"
    assert protocol =~ "| `push_unavailable` |"

    for words <- [
          "### Android, through Fermix's push relay",
          "https://push.fermix.ai/v1/push",
          ~s({"service":"fcm","address":"<the phone's address>","ttl":86400,"body":"<the sealed message>"}),
          "2,150 bytes",
          "2,867 characters",
          "Firebase Installation ID",
          ~s({"v":1,"kind":"message","profile_id":"main","server_seq":42,"approval_id":null,) <>
            ~s("preview_text":"…"}),
          "`push_subscribe`",
          ~s({"error":"gone"}),
          "webpush_vectors.json"
        ] do
      assert section =~ words, words
    end

    # Draft 1's direct route, gone with the home's key (M99 §16).
    for gone <- [
          "`webpush`",
          "hello_ack.push_key",
          "push_key?",
          "webpush_unavailable",
          "fcm.googleapis.com",
          "vapid"
        ] do
      refute protocol =~ gone, gone
    end

    refute section =~ "Only an `ios` phone is pushed"
    refute section =~ "An `android` phone is pushed nothing"
    assert File.exists?(Path.join(@priv_dir, "webpush_vectors.json"))
  end

  # M75 §5.3: the table a phone, a desktop and wave-two responders read is the
  # one the session enforces.
  test "documentation's table of who may send what is Mobile.Peers'", %{protocol: protocol} do
    [_before, section] = String.split(protocol, "## Who may send what", parts: 2)
    [section, _after] = String.split(section, "\n## ", parts: 2)

    rows =
      for line <- String.split(section, "\n"),
          [_all, kind, sends, sent] <- [Regex.run(~r/^\| (\w+) \| (.+) \| (.+) \|$/, line)],
          kind in Enum.map(Peers.kinds(), &Atom.to_string/1),
          into: %{} do
        {String.to_existing_atom(kind), {backticked(sends), backticked(sent)}}
      end

    assert Map.keys(rows) |> Enum.sort() == Enum.sort(Peers.kinds())

    for {kind, {sends, sent}} <- rows do
      assert sends == Peers.client_events(kind), "#{kind} sends"
      assert sent == Peers.server_events(kind), "#{kind} is sent"
    end
  end

  test "documentation names the four preludes and who serves each", %{protocol: protocol} do
    for {mode, use} <- [{"01", "paired phone's or desktop's"}, {"02", "pairing window"}] do
      assert protocol =~ "`46 58 4d 31 #{mode}`"
      assert protocol =~ use
    end

    for mode <- ~w(03 04), do: assert(protocol =~ "`46 58 4d 31 #{mode}`")
    assert protocol =~ ~r/Only an open enrollment window on the primary\s+serves `0x03`/
    assert protocol =~ ~r/only a candidate engine\s+serves `0x04`/
  end

  # M75 §5.2: each chunked event publishes the field its payloads are told
  # apart by and its bound, in the schema and the table, as `Mobile.Chunks`
  # reassembles them.
  test "every chunked event publishes its key and bound, and they are Chunks'",
       %{schema: schema, protocol: protocol} do
    chunked =
      for {name, definition} <- schema["$defs"], definition["x-chunked"] == true, do: name

    assert Enum.sort(chunked) == Chunks.chunked_events()

    [_before, section] = String.split(protocol, "## Chunked payloads", parts: 2)
    [section, _after] = String.split(section, "\n## ", parts: 2)

    for type <- chunked do
      definition = schema["$defs"][type]
      {:ok, key} = Chunks.key_field(type)
      assert definition["x-chunk-key"] == key, type
      assert ~w(index last) -- definition["required"] == [], type
      assert definition["x-raw-bytes"] == true, type
      assert section =~ "| `#{type}` | `#{key}` |", type

      {:ok, bound} = Chunks.bound(type)
      assert definition["x-max-payload-bytes"] == bound, type
    end
  end

  # PROTOCOL.md "Desktop sessions": a run of `companion_line` frames carries
  # one line of the companion connection, without its newline, which the
  # companion protocol reads as it reads a line from its socket.
  test "every companion_line run in the fixtures joins into one companion line" do
    companion = @companion_schema_path |> File.read!() |> Jason.decode!()

    for {path, ref} <- [
          {@client_binary_fixtures, "clientEvent"},
          {@server_binary_fixtures, "serverEvent"}
        ] do
      lines = companion_lines(path)
      assert lines != [], "no companion line in #{Path.basename(path)}"

      for line <- lines do
        refute String.ends_with?(line, "\n"), line
        assert WireSchema.errors(Jason.decode!(line), WireSchema.ref(ref), companion) == [], line
      end
    end
  end

  test "the schema publishes a packed line's words as the codec reads them", %{schema: schema} do
    envelope = %{"v" => 3, "seq" => 2, "channel" => 2}
    open = Map.merge(envelope, %{"t" => "companion_open", "scope" => "code"})
    line = Map.merge(envelope, %{"t" => "companion_line", "index" => 0, "last" => true})

    for {header, bytes, read?} <- [
          {Map.put(open, "deflate", true), <<>>, true},
          {Map.put(open, "deflate", false), <<>>, true},
          {Map.put(open, "deflate", "yes"), <<>>, false},
          {Map.merge(line, %{"z" => "deflate", "deflate" => true}), "x", true},
          {Map.put(line, "z", "gzip"), "x", false},
          {Map.put(line, "deflate", 1), "x", false}
        ] do
      decoded = Protocol.decode_client_frame(frame(header, bytes))
      assert match?({:ok, _event}, decoded) == read?, inspect(header)
      assert client_errors(header, schema) == [] == read?, inspect(header)
    end

    for {z, read?} <- [{"deflate", true}, {"gzip", false}] do
      header = Map.put(line, "z", z)

      encoded =
        Protocol.encode_server_frame("companion_line", Map.drop(header, ~w(v t seq)), 2, "x")

      assert match?({:ok, _frame}, encoded) == read?
      assert server_errors(header, schema) == [] == read?
    end
  end

  # The line is read from its bytes; the engine's own packing may give other
  # bytes for it on another release of zlib.
  test "the packed line's golden unpacks to the line it names, which the Code schema takes", %{
    schema: schema,
    protocol: protocol
  } do
    %{"header" => header, "bytes_b64" => bytes, "line" => line} =
      @packed_line |> File.read!() |> Jason.decode!()

    bytes = Base.decode64!(bytes)
    assert server_errors(header, schema) == []
    fields = Map.drop(header, ~w(v t seq))
    assert {:ok, _frame} = Protocol.encode_server_frame(header["t"], fields, header["seq"], bytes)

    assert byte_size(line) >= 1_400 and byte_size(bytes) < byte_size(line)
    {:ok, bound} = Chunks.bound("companion_line")
    assert Deflate.unpack(header, bytes, bound) == {:ok, line}

    coding = @coding_schema_path |> File.read!() |> Jason.decode!()
    assert %{"type" => "coding_result", "coding_v" => 2, "result" => result} = Jason.decode!(line)
    assert WireSchema.errors(result, WireSchema.ref("coding_options_result"), coding) == []

    [_before, section] = String.split(protocol, "### Packed lines", parts: 2)
    [section, _after] = String.split(section, "\n### ", parts: 2)

    for word <- [
          ~s("deflate":true),
          ~s("z": "deflate"),
          "RFC 1951",
          "1,400 bytes",
          "at most 1 MiB packed and at most 1 MiB unpacked",
          "coding_packed_line.json"
        ],
        do: assert(section =~ word, word)
  end

  test "a computer's further harnesses travel beside its Code detail, as the documented row says",
       %{schema: schema, protocol: protocol} do
    payload = File.read!(@coding_offer)
    assert {:ok, [%{id: "coding", detail: detail, agents: more}]} = Offers.decode(payload)
    assert byte_size(detail) <= 64
    assert {:ok, %{agents: agents}} = CodingLink.parse(detail, more)
    assert Enum.map(agents, & &1.vendor) == ~w(codex claude paper)
    assert protocol =~ "| `agents?` |"

    description = get_in(schema, ~w($defs offers description))
    for word <- ["agents?", "{vendor, state}"], do: assert(description =~ word, word)
    [_before, section] = String.split(protocol, "### Linked execution", parts: 2)
    [section, _after] = String.split(section, "\n### ", parts: 2)

    words =
      ~w(`agents` `knows` `usage_v` `fast_v: `compact_v: `commands_v: `reason_v:
         `stop_step_v: `folders_v: `rewind_v: `goal_v: `runs_v: coding_offer.json)

    for word <- words, do: assert(section =~ word, word)
  end

  test "a computer says beside its Code detail which words of an app's it takes",
       %{schema: schema, protocol: protocol} do
    assert {:ok, [%{id: "coding"} = offer]} = @coding_offer |> File.read!() |> Offers.decode()

    for word <- AppWords.all() do
      assert offer[word] == 1, "#{word}"
      assert protocol =~ "| `#{word}?` |"
      assert get_in(schema, ~w($defs offers description)) =~ "#{word}?"
    end
  end

  test "a phone's word that it can start a session of any harness is 1 and nothing else",
       %{schema: schema, protocol: protocol} do
    coding = &%{"commands" => [], "max_media_bytes" => 1, "coding" => &1}
    errors = &WireSchema.errors(coding.(&1), WireSchema.ref("caps"), schema)
    assert errors.(%{"version" => 2, "notices_v" => 1, "agents_v" => 1}) == []
    refute errors.(%{"version" => 2, "agents_v" => 2}) == []
    assert protocol =~ "`agents_v = 1` alongside `version = 2`"
  end

  test "a phone's word that it draws what is left of a plan is 1 and nothing else",
       %{schema: schema, protocol: protocol} do
    coding = &%{"commands" => [], "max_media_bytes" => 1, "coding" => &1}
    errors = &WireSchema.errors(coding.(&1), WireSchema.ref("caps"), schema)
    assert errors.(%{"version" => 2, "agents_v" => 1, "usage_v" => 1}) == []
    refute errors.(%{"version" => 2, "usage_v" => 2}) == []
    assert protocol =~ "`usage_v = 1` alongside `version = 2`"
  end

  test "a phone's word that it draws fast mode is 1 and nothing else",
       %{schema: schema, protocol: protocol} do
    coding = &%{"commands" => [], "max_media_bytes" => 1, "coding" => &1}
    errors = &WireSchema.errors(coding.(&1), WireSchema.ref("caps"), schema)
    assert errors.(%{"version" => 2, "usage_v" => 1, "fast_v" => 1}) == []
    refute errors.(%{"version" => 2, "fast_v" => 2}) == []
    assert protocol =~ "includes `fast_v = 1` in the same place"
  end

  test "a phone's word that it can have a session compressed is 1 and nothing else",
       %{schema: schema, protocol: protocol} do
    coding = &%{"commands" => [], "max_media_bytes" => 1, "coding" => &1}
    errors = &WireSchema.errors(coding.(&1), WireSchema.ref("caps"), schema)
    assert errors.(%{"version" => 2, "fast_v" => 1, "compact_v" => 1}) == []
    refute errors.(%{"version" => 2, "compact_v" => 2}) == []
    assert protocol =~ "includes `compact_v = 1` there too"
  end

  test "a phone's word that it offers commands and skills is 1 and nothing else",
       %{schema: schema, protocol: protocol} do
    coding = &%{"commands" => [], "max_media_bytes" => 1, "coding" => &1}
    errors = &WireSchema.errors(coding.(&1), WireSchema.ref("caps"), schema)
    assert errors.(%{"version" => 2, "compact_v" => 1, "commands_v" => 1}) == []
    refute errors.(%{"version" => 2, "commands_v" => 2}) == []
    assert protocol =~ "includes `commands_v = 1` beside them"
  end

  test "a phone's word that it can say why with a no is 1 and nothing else",
       %{schema: schema, protocol: protocol} do
    coding = &%{"commands" => [], "max_media_bytes" => 1, "coding" => &1}
    errors = &WireSchema.errors(coding.(&1), WireSchema.ref("caps"), schema)
    assert errors.(%{"version" => 2, "compact_v" => 1, "reason_v" => 1}) == []
    refute errors.(%{"version" => 2, "reason_v" => true}) == []
    assert protocol =~ "includes `reason_v = 1` with these"
  end

  test "a phone's word that it can stop what one step left running is 1 and nothing else",
       %{schema: schema, protocol: protocol} do
    coding = &%{"commands" => [], "max_media_bytes" => 1, "coding" => &1}
    errors = &WireSchema.errors(coding.(&1), WireSchema.ref("caps"), schema)
    assert errors.(%{"version" => 2, "reason_v" => 1, "stop_step_v" => 1}) == []
    refute errors.(%{"version" => 2, "stop_step_v" => 2}) == []
    assert protocol =~ "includes `stop_step_v = 1` with these"
  end

  test "a phone's word that it shows a session's further folders is 1 and nothing else",
       %{schema: schema, protocol: protocol} do
    coding = &%{"commands" => [], "max_media_bytes" => 1, "coding" => &1}
    errors = &WireSchema.errors(coding.(&1), WireSchema.ref("caps"), schema)
    assert errors.(%{"version" => 2, "commands_v" => 1, "folders_v" => 1}) == []
    refute errors.(%{"version" => 2, "folders_v" => 2}) == []
    assert protocol =~ "includes `folders_v = 1` in the same place"
  end

  test "a phone's word that it can go back to an earlier message is 1 and nothing else",
       %{schema: schema, protocol: protocol} do
    coding = &%{"commands" => [], "max_media_bytes" => 1, "coding" => &1}
    errors = &WireSchema.errors(coding.(&1), WireSchema.ref("caps"), schema)
    assert errors.(%{"version" => 2, "folders_v" => 1, "rewind_v" => 1}) == []
    refute errors.(%{"version" => 2, "rewind_v" => 2}) == []
    assert protocol =~ "includes `rewind_v = 1` in the\nsame place too"
  end

  test "a phone's word that it can give a session a goal is 1 and nothing else",
       %{schema: schema, protocol: protocol} do
    coding = &%{"commands" => [], "max_media_bytes" => 1, "coding" => &1}
    errors = &WireSchema.errors(coding.(&1), WireSchema.ref("caps"), schema)
    assert errors.(%{"version" => 2, "rewind_v" => 1, "goal_v" => 1}) == []
    refute errors.(%{"version" => 2, "goal_v" => 2}) == []
    assert protocol =~ "includes `goal_v = 1` with them"
  end

  test "a phone's word that it shows a run's session that waits for approval is 1 and nothing else",
       %{schema: schema, protocol: protocol} do
    coding = &%{"commands" => [], "max_media_bytes" => 1, "coding" => &1}
    errors = &WireSchema.errors(coding.(&1), WireSchema.ref("caps"), schema)
    assert errors.(%{"version" => 2, "goal_v" => 1, "runs_v" => 1}) == []
    refute errors.(%{"version" => 2, "runs_v" => 2}) == []
    assert protocol =~ "includes `runs_v = 1` beside these"
  end

  test "every chunked run in the binary fixtures reassembles within its bound" do
    runs =
      for {path, decode} <- [
            {@client_binary_fixtures, :client},
            {@server_binary_fixtures, :server}
          ],
          fixture <- jsonl(path),
          Chunks.chunked?(fixture["header"]["t"]) do
        {decode, fixture["header"], Base.decode64!(fixture["bytes_b64"])}
      end

    grouped =
      Enum.group_by(runs, fn {direction, header, _bytes} ->
        {:ok, key} = Chunks.key_field(header["t"])
        {direction, header["t"], header[key]}
      end)

    for direction <- [:client, :server] do
      assert Enum.any?(grouped, fn {{dir, _t, _key}, run} ->
               dir == direction and length(run) > 1
             end),
             "no whole #{direction} chunked run of two or more frames"
    end

    for {{_direction, type, _key}, run} <- grouped do
      {:ok, bound} = Chunks.bound(type)

      result =
        Enum.reduce_while(run, {:more, Chunks.new(bound)}, fn {_dir, header, bytes},
                                                              {:more, acc} ->
          case Chunks.add(acc, header["index"], header["last"], bytes) do
            {:more, acc} -> {:cont, {:more, acc}}
            done -> {:halt, done}
          end
        end)

      assert {:done, _payload} = result, "#{type} run does not end at its last frame"
    end
  end

  # M89 §06: a trip holds at most 1,000 days and stops and its whole `trip`
  # stays within 768 KiB, so a phone's list channel carries one as one
  # companion line the daemon cuts into 60 KiB chunks. The golden is that run
  # at the row cap: its chunks are the daemon's cut, and its line is the trip
  # the engine draws from those rows, every date and leg its own.
  test "a trip at the row cap rides a phone's channel as one line in chunks, as the engine sends it" do
    run = trip_run(jsonl(@server_binary_fixtures))

    pieces =
      for %{"header" => header, "bytes_b64" => bytes} <- run,
          do: {header["index"], header["last"], Base.decode64!(bytes)}

    line = pieces |> Enum.map(fn {_index, _last, bytes} -> bytes end) |> IO.iodata_to_binary()

    assert length(pieces) > 1
    assert Chunks.split(line) == pieces
    assert run |> Enum.map(& &1["header"]["channel"]) |> Enum.uniq() |> length() == 1
    {:ok, bound} = Chunks.bound("companion_line")
    assert byte_size(line) <= bound

    event = Jason.decode!(line)
    assert %{"type" => "trip", "profile_id" => "main", "trip" => trip} = event
    assert length(trip["rows"]) == TripOps.max_rows()
    assert byte_size(Jason.encode!(trip)) <= TripOps.max_wire_bytes()

    {stored, rows, towns} = store_trip(trip)
    snapshot = %{trip: stored, rows: rows, towns: towns}

    assert CompanionTrips.object_payload("main", snapshot, false, %{}) ==
             Map.delete(event, "type")

    # M89: the widest a trip goes, a town on every day, still one line.
    days = Enum.filter(trip["rows"], &(&1["kind"] == "day"))
    assert days != [] and Enum.all?(days, &Map.has_key?(&1, "town"))

    stops = Enum.filter(trip["rows"], &(&1["kind"] == "stop"))
    assert Enum.any?(stops, &Map.has_key?(&1, "leg_m"))
    assert Enum.any?(stops, &(not Map.has_key?(&1, "place")))
    assert Enum.any?(stops, &(&1["fixed"] == true and is_binary(&1["note"])))

    minted = ~r/\At[ri]_[0-9a-hjkmnp-tv-z]{10}\z/

    for id <- [trip["trip_id"] | Enum.map(trip["rows"], & &1["row_id"])],
        do: assert(Regex.match?(minted, id), "#{id} is not an id the engine mints")

    for %{"place" => place} <- stops, do: assert(Place.cut(place) == {:ok, place})
  end

  # The frames of the one golden companion line that is a `trip`.
  defp trip_run(fixtures) do
    {_before, rest} = Enum.split_while(fixtures, &(not trip_start?(&1)))
    {middle, [last | _after]} = Enum.split_while(rest, &(&1["header"]["last"] != true))
    middle ++ [last]
  end

  defp trip_start?(%{"header" => %{"t" => "companion_line", "index" => 0}} = fixture),
    do: String.starts_with?(Base.decode64!(fixture["bytes_b64"]), ~s({"type":"trip",))

  defp trip_start?(_fixture), do: false

  # The store's trip and rows a golden `trip` was drawn from, without what
  # the engine derives from them: a day's date and a stop's leg.
  defp store_trip(trip) do
    stored = %{
      id: trip["trip_id"],
      title: trip["title"],
      rev: trip["rev"],
      starts_on: trip["starts_on"] && Date.from_iso8601!(trip["starts_on"]),
      timezone: trip["timezone"],
      removed_at: nil,
      near: nil
    }

    rows = trip["rows"]

    towns =
      for %{"kind" => "day", "town" => town} = row <- rows,
          into: %{},
          do: {row["row_id"], store_town(town)}

    {stored, Enum.map(rows, &store_row/1), towns}
  end

  # A day the store keeps its own near for, named here by its id, whose town
  # the wire carries.
  defp store_row(%{"kind" => "day"} = row) do
    %{
      id: row["row_id"],
      kind: :day,
      text: Map.get(row, "text", ""),
      timezone: row["timezone"],
      near: if(Map.has_key?(row, "town"), do: row["row_id"])
    }
  end

  defp store_row(%{"kind" => "stop"} = row) do
    %{
      id: row["row_id"],
      kind: :stop,
      text: row["text"],
      time: row["time"],
      duration: row["duration"],
      fixed: row["fixed"] == true,
      note: row["note"],
      place: row["place"],
      near: nil
    }
  end

  defp store_town(town) do
    %{
      name: town["name"],
      latitude: town["latitude"],
      longitude: town["longitude"],
      radius_meters: town["radius_meters"]
    }
  end

  defp backticked(text),
    do: Regex.scan(~r/`([a-z_]+)`/, text, capture: :all_but_first) |> List.flatten()

  defp sha256_file(path), do: path |> File.read!() |> sha256()
  defp sha256(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  defp jsonl(path) do
    path
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  # Each golden row a block sent by name rides, with that block.
  defp named_goldens do
    for header <- jsonl(@server_fixtures),
        header["t"] in ~w(text_done row history_page),
        row <- [header | Map.get(header, "messages", [])],
        %{"type" => type} = block <- Map.get(row, "blocks", []),
        type in ~w(choices email_drafts),
        do: {header, block}
  end

  # A golden payload's rows as the engine stores them: a row with drafts holds
  # its sentence, then each draft's words, the sentence left out when empty.
  defp stored_rows(%{"messages" => messages} = page),
    do: %{page | "messages" => Enum.map(messages, &stored_row(&1, "content"))}

  defp stored_rows(row), do: stored_row(row, "text")

  defp stored_row(row, key) do
    case Enum.find(Map.get(row, "blocks", []), &(&1["type"] == "email_drafts")) do
      nil ->
        row

      %{"drafts" => drafts} ->
        words = Enum.map_join(drafts, "\n\n", & &1["text"])
        Map.update!(row, key, &if(&1 == "", do: words, else: &1 <> "\n\n" <> words))
    end
  end

  # A stored payload as a reader sent no block by name is sent it.
  defp without_named(%{"messages" => messages} = page),
    do: %{page | "messages" => Enum.map(messages, &without_named/1)}

  defp without_named(row) do
    case Enum.reject(Map.get(row, "blocks", []), &(&1["type"] in ~w(choices email_drafts))) do
      [] -> Map.delete(row, "blocks")
      kept -> Map.put(row, "blocks", kept)
    end
  end

  defp row_texts(%{"messages" => messages}), do: Enum.map(messages, & &1["content"])
  defp row_texts(row), do: [row["text"]]

  defp ordered_objects(%Jason.OrderedObject{values: values} = object),
    do: [object | Enum.flat_map(values, fn {_key, value} -> ordered_objects(value) end)]

  defp ordered_objects(values) when is_list(values), do: Enum.flat_map(values, &ordered_objects/1)
  defp ordered_objects(_scalar), do: []

  # The documented order of a draft's keys, its mailbox's and its block's;
  # any other object's keys as they are.
  defp documented_order(keys) do
    cond do
      "draft_id" in keys ->
        Enum.filter(~w(draft_id from to cc bcc subject body text), &(&1 in keys))

      "plugin" in keys ->
        Enum.filter(~w(plugin name address), &(&1 in keys))

      "drafts" in keys ->
        ~w(type drafts)

      "choices" in keys ->
        ~w(type choices)

      true ->
        keys
    end
  end

  # A fixture file's companion lines: each channel's frames in file order,
  # joined at each `last`.
  defp companion_lines(path) do
    path
    |> jsonl()
    |> Enum.filter(&(&1["header"]["t"] == "companion_line"))
    |> Enum.group_by(& &1["header"]["channel"])
    |> Enum.flat_map(fn {_channel, frames} -> join_lines(frames) end)
  end

  defp join_lines(frames) do
    {lines, []} = Enum.reduce(frames, {[], []}, &join_frame/2)
    Enum.reverse(lines)
  end

  defp join_frame(fixture, {lines, run}) do
    assert fixture["header"]["index"] == length(run)
    run = [Base.decode64!(fixture["bytes_b64"]) | run]

    if fixture["header"]["last"],
      do: {[run |> Enum.reverse() |> IO.iodata_to_binary() | lines], []},
      else: {lines, run}
  end

  defp client_headers do
    jsonl(@client_fixtures) ++ Enum.map(jsonl(@client_binary_fixtures), & &1["header"])
  end

  defp server_headers do
    jsonl(@server_fixtures) ++ Enum.map(jsonl(@server_binary_fixtures), & &1["header"])
  end

  defp server_event(type, payload) do
    Map.merge(payload, %{"v" => 2, "t" => type, "seq" => 1})
  end

  # A golden's payload, changed, encoded again at the golden's own version.
  defp encode_at(golden, type, payload),
    do: Protocol.encode_server_frame(type, payload, 1, <<>>, version: golden["v"])

  # A golden's payload, one field set.
  defp payload(golden), do: Map.drop(golden, ~w(v t seq))
  defp payload(golden, value, field \\ "push"), do: golden |> payload() |> Map.put(field, value)

  defp hello_ack_payload do
    %{
      "session_id" => "session",
      "min_version" => 2,
      "max_version" => 3,
      "profiles" => [%{"id" => "main", "name" => "Fermix"}],
      "candidates" => [],
      "history_head_seq" => 0,
      "read_up_to_seq" => 0,
      "caps" => %{"commands" => [], "max_media_bytes" => 1}
    }
  end

  defp server_errors(event, schema),
    do: WireSchema.errors(event, WireSchema.ref("serverEvent"), schema)

  defp client_errors(event, schema),
    do: WireSchema.errors(event, WireSchema.ref("clientEvent"), schema)

  defp call_caps(available?, reason) do
    call = %{"available" => available?, "min_version" => 2, "max_version" => 3, "camera" => false}
    if reason, do: Map.put(call, "reason", reason), else: call
  end

  defp text_done(truncated) do
    %{"turn_id" => "turn-1", "server_seq" => 1, "text" => "Hi", "truncated" => truncated}
  end

  # The inputs the daemon builds a pairing link from, recovered from a link.
  defp pairing_opts(query) do
    identity = %{
      gateway_public_key: Base.decode64!(query["gateway_pk"]),
      tls_fingerprint: Base.decode16!(query["tls_fp"], case: :lower)
    }

    window = %{
      session_id: "session",
      secret: Base.decode64!(query["secret"]),
      identity: identity,
      opened_at_ms: 0,
      expires_at_ms: PairManager.max_ttl_ms()
    }

    candidates =
      query["candidates"]
      |> Jason.decode!()
      |> Enum.map(&%{address: &1, interface: "en0", scope: :lan})

    route =
      if Map.has_key?(query, "iroh") do
        candidate = %{
          "kind" => "iroh",
          "node_id" => query["iroh"],
          "relays" => Relays.to_wire(Relays.current().relays),
          "relays_rev" => query["relays_rev"]
        }

        fn :rail -> {:ok, candidate} end
      else
        fn :rail -> :none end
      end

    [
      iroh_helper: :rail,
      iroh_candidate: route,
      config: [enabled: true],
      pair_manager: :pair,
      whereis: fn FermixChannels.Mobile.Supervisor -> self() end,
      listener: :listener,
      open_pair: fn :pair -> {:ok, window} end,
      listener_info: fn :listener ->
        {:ok, {{0, 0, 0, 0}, String.to_integer(query["port"])}}
      end,
      discover: fn -> {:ok, candidates} end,
      host_label: fn -> query["name"] end,
      profile: query["profile"]
    ]
  end

  defp iroh_candidate?(header),
    do: Enum.any?(Map.get(header, "candidates", []), &(&1["kind"] == "iroh"))

  defp compact_relays(relays) do
    Enum.map_join(relays, ",", &"#{URI.parse(&1["url"]).host}:#{&1["quic_port"]}")
  end

  defp frame(header, bytes \\ <<>>) do
    json = Jason.encode!(header)
    <<byte_size(json)::32, json::binary, bytes::binary>>
  end

  defp decode_header(<<size::32, rest::binary>>) do
    <<json::binary-size(size), _bytes::binary>> = rest
    Jason.decode!(json)
  end
end
