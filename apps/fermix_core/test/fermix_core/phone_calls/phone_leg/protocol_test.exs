defmodule FermixCore.PhoneCalls.PhoneLeg.ProtocolTest do
  use ExUnit.Case, async: true

  alias FermixCore.PhoneCalls.PhoneLeg.Dial
  alias FermixCore.PhoneCalls.PhoneLeg.Protocol

  @password "invented-trunk-password-7Qx"
  @frame Base.encode64(:binary.copy(<<0x7F>>, 160))

  defp dial(fields \\ []) do
    struct!(
      Dial,
      Keyword.merge(
        [
          server: %{host: "sip.example.net", port: 5061},
          destination: "+12125550123",
          caller_number: "+14155550142",
          username: "invented-connection",
          password: @password,
          max_call_ms: 600_000
        ],
        fields
      )
    )
  end

  defp written({:ok, line}), do: IO.iodata_to_binary(line)

  describe "dial/1" do
    test "writes one line in the protocol's field order, stun and roots only when given" do
      assert written(Protocol.dial(dial())) ==
               ~s({"op":"dial","server":{"host":"sip.example.net","port":5061},) <>
                 ~s("destination":"+12125550123","caller_number":"+14155550142",) <>
                 ~s("username":"invented-connection","password":"#{@password}",) <>
                 ~s("max_call_ms":600000}\n)

      line = written(Protocol.dial(dial(stun: %{host: "stun.example.net", port: 3478})))

      assert line =~
               ~s("server":{"host":"sip.example.net","port":5061},) <>
                 ~s("stun":{"host":"stun.example.net","port":3478},"destination")

      pem = "-----BEGIN CERTIFICATE-----\ninvented\n-----END CERTIFICATE-----\n"
      server = %{host: "127.0.0.1", port: 15_061, roots_pem: pem}

      assert written(Protocol.dial(dial(server: server))) =~
               ~s("server":{"host":"127.0.0.1","port":15061,"roots_pem":"-----BEGIN ) <>
                 ~s(CERTIFICATE-----\\ninvented\\n-----END CERTIFICATE-----\\n"},)
    end

    test "a host is a DNS name or an IPv4 address, never IPv6" do
      for host <- ["sip.example.net", "localhost", "a-b.example", "127.0.0.1", "203.0.113.7"] do
        assert {:ok, _line} = Protocol.dial(dial(server: %{host: host, port: 5061})), host
        assert {:ok, _line} = Protocol.dial(dial(stun: %{host: host, port: 3478})), host
      end

      for host <- [
            "::1",
            "2001:db8::5",
            "::ffff:127.0.0.1",
            "",
            "-sip.example.net",
            "sip-.example.net",
            "sip_trunk.example.net",
            "sip example.net",
            "sip.example.net.",
            "[::1]",
            String.duplicate("a", 64) <> ".example",
            Enum.join(List.duplicate("abcdefghi", 26), "."),
            <<0xFF>>,
            nil,
            5061
          ] do
        assert Protocol.dial(dial(server: %{host: host, port: 5061})) ==
                 {:error, {:invalid, :server}}

        assert Protocol.dial(dial(stun: %{host: host, port: 3478})) == {:error, {:invalid, :stun}}
      end
    end

    test "a port is 1 to 65535" do
      for port <- [1, 65_535] do
        assert {:ok, _line} = Protocol.dial(dial(server: %{host: "sip.example.net", port: port}))
      end

      for port <- [0, 65_536, -1, "5061", 5061.0, nil] do
        assert Protocol.dial(dial(server: %{host: "sip.example.net", port: port})) ==
                 {:error, {:invalid, :server}}

        assert Protocol.dial(dial(stun: %{host: "stun.example.net", port: port})) ==
                 {:error, {:invalid, :stun}}
      end
    end

    test "the server holds a host, a port and a stand-in's roots, and stun only the two" do
      for server <- [
            %{host: "sip.example.net"},
            %{port: 5061},
            %{host: "sip.example.net", port: 5061, transport: "tls"},
            "sip.example.net:5061",
            nil
          ] do
        assert Protocol.dial(dial(server: server)) == {:error, {:invalid, :server}}
      end

      for pem <- ["", nil, 7, <<0xFF>>] do
        server = %{host: "sip.example.net", port: 5061, roots_pem: pem}
        assert Protocol.dial(dial(server: server)) == {:error, {:invalid, :roots_pem}}
      end

      for stun <- [
            %{host: "stun.example.net"},
            %{host: "stun.example.net", port: 3478, roots_pem: "x"},
            "stun.example.net"
          ] do
        assert Protocol.dial(dial(stun: stun)) == {:error, {:invalid, :stun}}
      end
    end

    test "both numbers are E.164" do
      for number <- ["12125550123", "+0212555012", "+1 212 555 0123", "", "+", nil] do
        assert Protocol.dial(dial(destination: number)) == {:error, {:invalid, :destination}}
        assert Protocol.dial(dial(caller_number: number)) == {:error, {:invalid, :caller_number}}
      end
    end

    test "the username and password are text with no CR, LF or NUL" do
      for value <- ["", "in\nvented", "in\rvented", "in" <> <<0>> <> "vented", <<0xFF>>, nil, :x] do
        assert Protocol.dial(dial(username: value)) == {:error, {:invalid, :username}}
        assert Protocol.dial(dial(password: value)) == {:error, {:invalid, :password}}
      end

      assert {:ok, _line} = Protocol.dial(dial(password: "in\tvented \"quoted\" pässword"))
    end

    # The connection's one credential rule (`CarrierProfile.check_credential/2`).
    test "a username is 1 to 256 bytes and a password 1 to 4,096" do
      assert {:ok, _line} = Protocol.dial(dial(username: String.duplicate("u", 256)))
      assert {:ok, _line} = Protocol.dial(dial(password: String.duplicate("p", 4_096)))

      assert Protocol.dial(dial(username: String.duplicate("u", 257))) ==
               {:error, {:invalid, :username}}

      assert Protocol.dial(dial(password: String.duplicate("p", 4_097))) ==
               {:error, {:invalid, :password}}
    end

    test "max_call_ms is 1 to 7,200,000" do
      for ms <- [1, 7_200_000], do: assert({:ok, _line} = Protocol.dial(dial(max_call_ms: ms)))

      for ms <- [0, 7_200_001, -1, 1.5, "60000", nil] do
        assert Protocol.dial(dial(max_call_ms: ms)) == {:error, {:invalid, :max_call_ms}}
      end
    end

    test "a line past the protocol's bound is refused" do
      pem = String.duplicate("x", Protocol.max_line_bytes())
      server = %{host: "sip.example.net", port: 5061, roots_pem: pem}

      assert Protocol.dial(dial(server: server)) == {:error, :line_too_long}
    end

    test "a refusal names the field, never the value, and a dial prints without its password" do
      refused = "#{@password}\n"

      assert {:error, {:invalid, :password}} = error = Protocol.dial(dial(password: refused))
      refute inspect(error) =~ @password
      refute inspect(dial()) =~ @password
    end
  end

  describe "audio/1" do
    test "writes one frame, the base64 string as given" do
      assert written(Protocol.audio(@frame)) == ~s({"op":"audio","pcmu":"#{@frame}"}\n)
    end

    test "refuses anything but the canonical base64 of exactly 160 bytes" do
      for pcmu <- [
            Base.encode64(:binary.copy(<<0x7F>>, 159)),
            Base.encode64(:binary.copy(<<0x7F>>, 161)),
            Base.encode64(<<>>),
            String.trim_trailing(@frame, "="),
            String.replace_suffix(@frame, "w==", "x=="),
            String.replace(@frame, "f", "!"),
            String.replace(@frame, "f", "-"),
            :binary.copy(<<0x7F>>, 160),
            nil
          ] do
        assert Protocol.audio(pcmu) == {:error, {:invalid, :pcmu}}
      end
    end
  end

  describe "key/2" do
    test "writes each keypad key the engine knows" do
      for key <- String.graphemes("0123456789*#ABCD") do
        assert written(Protocol.key("k1", key)) == ~s({"op":"key","id":"k1","key":"#{key}"}\n)
      end
    end

    test "refuses any other key, and an id that is not 1 to 64 bytes of text" do
      for key <- ["E", "a", "55", "", " ", nil, 5] do
        assert Protocol.key("k1", key) == {:error, {:invalid, :key}}
      end

      for id <- ["", String.duplicate("k", 65), <<0xFF>>, nil, 1] do
        assert Protocol.key(id, "5") == {:error, {:invalid, :id}}
      end

      longest = String.duplicate("k", 64)
      assert written(Protocol.key(longest, "#")) =~ ~s("id":"#{longest}")
      assert written(Protocol.key(~s(k"1), "#")) =~ ~s("id":"k\\"1")
    end
  end

  test "clear/0 and hangup/0 write their one line" do
    assert IO.iodata_to_binary(Protocol.clear()) == ~s({"op":"clear"}\n)
    assert IO.iodata_to_binary(Protocol.hangup()) == ~s({"op":"hangup"}\n)
  end

  describe "decode_event/1" do
    test "reads every event" do
      call_id = "a1~!@#$%^&*()_+-=[]{}|;:,.<>?/" <> String.duplicate("c", 225)
      id = String.duplicate("k", 64)
      detail = String.duplicate("d", 512)

      for {line, event} <- [
            {~s({"event":"hello","protocol_version":2,"helper_version":"0.2.0-rc.1"}),
             {:hello, 2, "0.2.0-rc.1"}},
            {~s({"event":"trying","call_id":"#{call_id}"}), {:trying, call_id}},
            {~s({"event":"ringing"}), :ringing},
            {~s({"event":"answered"}), :answered},
            {~s({"event":"audio","pcmu":"#{@frame}"}), {:audio, @frame}},
            {~s({"event":"key_sent","id":"#{id}"}), {:key_sent, id}},
            {~s({"event":"key_failed","id":"k3","reason":"call_ended"}),
             {:key_failed, "k3", :call_ended}},
            {~s({"event":"no_media"}), :no_media},
            {~s({"event":"failed","sent":true,"status":null,"reason":"connection_lost","detail":""}),
             {:failed, %{sent: true, status: nil, reason: :connection_lost, detail: ""}}},
            {~s({"event":"failed","sent":true,"status":401,"reason":"unauthorized","detail":"#{detail}"}),
             {:failed, %{sent: true, status: 401, reason: :unauthorized, detail: detail}}},
            {~s({"event":"failed","sent":true,"status":699,"reason":"rejected","detail":"x"}),
             {:failed, %{sent: true, status: 699, reason: :rejected, detail: "x"}}},
            {~s({"event":"failed","sent":true,"status":null,"reason":"srtp_not_agreed","detail":"x"}),
             {:failed, %{sent: true, status: nil, reason: :srtp_not_agreed, detail: "x"}}},
            {~s({"event":"failed","sent":true,"status":null,"reason":"media_not_agreed","detail":""}),
             {:failed, %{sent: true, status: nil, reason: :media_not_agreed, detail: ""}}},
            {~s({"event":"failed","sent":true,"status":null,"reason":"no_answer_from_carrier","detail":"x"}),
             {:failed, %{sent: true, status: nil, reason: :no_answer_from_carrier, detail: "x"}}},
            {~s({"event":"ended","by":"limit","acknowledged":false,"duration_ms":7200000}),
             {:ended, %{by: :limit, acknowledged: false, duration_ms: 7_200_000}}},
            {~s({"event":"ended","by":"connection_lost","acknowledged":false,"duration_ms":5}),
             {:ended, %{by: :connection_lost, acknowledged: false, duration_ms: 5}}},
            {~s({"event":"ended","by":"local","acknowledged":false,"duration_ms":0}),
             {:ended, %{by: :local, acknowledged: false, duration_ms: 0}}},
            {~s({"event":"log","level":"info","message":""}), {:log, :info, ""}},
            {~s({"event":"error","code":"internal","message":"#{detail}"}),
             {:error, :internal, detail}}
          ] do
        assert Protocol.decode_event(line) == {:ok, event}, line
      end
    end

    test "a line that is not one JSON object naming a known event is refused" do
      for {line, reason} <- [
            {"not json", :not_json},
            {"", :not_json},
            {~s({"event":"ringing"} {"event":"ringing"}), :not_json},
            {"[]", :not_an_event},
            {~s("ringing"), :not_an_event},
            {"42", :not_an_event},
            {"null", :not_an_event},
            {~s({"op":"dial"}), :not_an_event},
            {~s({"event":7}), :not_an_event},
            {~s({"event":null}), :not_an_event},
            {~s({"event":"surprise"}), :unknown_event},
            {~s({"event":"Ringing"}), :unknown_event},
            {String.duplicate(" ", Protocol.max_line_bytes() + 1), :line_too_long}
          ] do
        assert Protocol.decode_event(line) == {:error, reason}, line
      end

      # The bound counts the line, not its newline: a line of exactly the bound
      # is read.
      padded = ~s({"event":"ringing"}) <> String.duplicate(" ", Protocol.max_line_bytes() - 19)
      assert byte_size(padded) == Protocol.max_line_bytes()
      assert Protocol.decode_event(padded) == {:ok, :ringing}
    end

    test "a missing field is named, and an unknown one refused without its name" do
      assert Protocol.decode_event(~s({"event":"trying"})) ==
               {:error, {:missing_field, :trying, :call_id}}

      assert Protocol.decode_event(~s({"event":"failed","sent":true,"status":null,"reason":"x"})) ==
               {:error, {:missing_field, :failed, :detail}}

      assert {:error, {:unknown_field, :ringing}} =
               error = Protocol.decode_event(~s({"event":"ringing","invented_secret":"value"}))

      refute inspect(error) =~ "invented_secret"

      assert Protocol.decode_event(~s({"event":"trying","call_id":"c","extra":1})) ==
               {:error, {:unknown_field, :trying}}
    end

    # JSON lets a key repeat, and a decoder keeps one of the values; the
    # protocol refuses the line instead of guessing which.
    test "a repeated field is refused, naming the event" do
      assert Protocol.decode_event(~s({"event":"trying","call_id":"c1","call_id":"c2"})) ==
               {:error, {:repeated_field, :trying}}

      assert Protocol.decode_event(~s({"event":"ringing","event":"ringing"})) ==
               {:error, {:repeated_field, :ringing}}
    end

    test "a value of the wrong type or out of range is refused, naming the field" do
      for {line, event, field} <- [
            {~s({"event":"hello","protocol_version":0,"helper_version":"0.1.0"}), :hello,
             :protocol_version},
            {~s({"event":"hello","protocol_version":"1","helper_version":"0.1.0"}), :hello,
             :protocol_version},
            {~s({"event":"hello","protocol_version":1.0,"helper_version":"0.1.0"}), :hello,
             :protocol_version},
            {~s({"event":"hello","protocol_version":1,"helper_version":""}), :hello,
             :helper_version},
            {~s({"event":"hello","protocol_version":1,"helper_version":1}), :hello,
             :helper_version},
            {~s({"event":"trying","call_id":""}), :trying, :call_id},
            {~s({"event":"trying","call_id":"#{String.duplicate("c", 256)}"}), :trying, :call_id},
            {~s({"event":"trying","call_id":7}), :trying, :call_id},
            # A SIP Call-ID: printable ASCII with no space.
            {~s({"event":"trying","call_id":"call id"}), :trying, :call_id},
            {~s({"event":"trying","call_id":"call\\tid"}), :trying, :call_id},
            {~s({"event":"trying","call_id":"caf\u00e9-1"}), :trying, :call_id},
            {~s({"event":"trying","call_id":"call\u007fid"}), :trying, :call_id},
            {~s({"event":"audio","pcmu":"#{Base.encode64(:binary.copy(<<0>>, 159))}"}), :audio,
             :pcmu},
            {~s({"event":"audio","pcmu":null}), :audio, :pcmu},
            {~s({"event":"key_sent","id":""}), :key_sent, :id},
            {~s({"event":"key_sent","id":"#{String.duplicate("k", 65)}"}), :key_sent, :id},
            {~s({"event":"key_failed","id":"k1","reason":"tired"}), :key_failed, :reason},
            {~s({"event":"key_failed","id":1,"reason":"call_ended"}), :key_failed, :id},
            {failed(sent: ~s("yes")), :failed, :sent},
            {failed(status: "200"), :failed, :status},
            {failed(status: "700"), :failed, :status},
            {failed(status: ~s("403")), :failed, :status},
            {failed(reason: ~s("declined")), :failed, :reason},
            {failed(detail: ~s("#{String.duplicate("d", 513)}")), :failed, :detail},
            {failed(detail: "null"), :failed, :detail},
            {ended(by: ~s("nobody")), :ended, :by},
            {ended(acknowledged: ~s("yes")), :ended, :acknowledged},
            {ended(duration_ms: "-1"), :ended, :duration_ms},
            {ended(duration_ms: "1.5"), :ended, :duration_ms},
            {~s({"event":"log","level":"debug","message":"x"}), :log, :level},
            {~s({"event":"log","level":"warn","message":"#{String.duplicate("m", 513)}"}), :log,
             :message},
            {~s({"event":"error","code":"oops","message":"x"}), :error, :code},
            {~s({"event":"error","code":"internal","message":null}), :error, :message}
          ] do
        assert Protocol.decode_event(line) == {:error, {:invalid_field, event, field}}, line
      end
    end

    test "fields at odds with each other are refused" do
      for {line, event, field} <- [
            # A request that never left is unreachable, and an unreachable one never left.
            {failed(sent: "false", reason: ~s("rejected")), :failed, :sent},
            {failed(sent: "true", status: "null", reason: ~s("unreachable")), :failed, :sent},
            # It has no carrier status; a rejection always has one.
            {failed(sent: "false", status: "403", reason: ~s("unreachable")), :failed, :status},
            {failed(status: "null", reason: ~s("rejected")), :failed, :status},
            # The carrier answered and the helper could not carry its audio, or
            # no final answer came: no carrier status either way.
            {failed(status: "488", reason: ~s("srtp_not_agreed")), :failed, :status},
            {failed(status: "415", reason: ~s("media_not_agreed")), :failed, :status},
            {failed(status: "408", reason: ~s("no_answer_from_carrier")), :failed, :status},
            {failed(status: "503", reason: ~s("connection_lost")), :failed, :status},
            # The carrier confirms a remote hang-up by sending it; a lost
            # connection confirms nothing.
            {ended(by: ~s("remote"), acknowledged: "false"), :ended, :acknowledged},
            {ended(by: ~s("connection_lost"), acknowledged: "true"), :ended, :acknowledged}
          ] do
        assert Protocol.decode_event(line) == {:error, {:invalid_field, event, field}}, line
      end

      assert {:ok, {:failed, %{sent: false, status: nil}}} =
               Protocol.decode_event(
                 failed(sent: "false", status: "null", reason: ~s("unreachable"))
               )
    end

    test "a refusal never carries the value it refused" do
      secret = "invented-secret-value"

      for line <- [
            ~s({"event":"log","level":"#{secret}","message":"x"}),
            ~s({"event":"trying","call_id":"#{secret}#{String.duplicate("c", 255)}"}),
            ~s({"event":"#{secret}"})
          ] do
        assert {:error, reason} = Protocol.decode_event(line)
        refute inspect(reason) =~ secret
      end
    end
  end

  # A `failed` line with the given raw JSON values in place of a rejection's.
  defp failed(values) do
    fields =
      Keyword.merge(
        [sent: "true", status: "486", reason: ~s("rejected"), detail: ~s("x")],
        values
      )

    ~s({"event":"failed","sent":#{fields[:sent]},"status":#{fields[:status]},) <>
      ~s("reason":#{fields[:reason]},"detail":#{fields[:detail]}})
  end

  defp ended(values) do
    fields = Keyword.merge([by: ~s("local"), acknowledged: "true", duration_ms: "10"], values)

    ~s({"event":"ended","by":#{fields[:by]},"acknowledged":#{fields[:acknowledged]},) <>
      ~s("duration_ms":#{fields[:duration_ms]}})
  end
end
