defmodule FermixCore.PhoneCalls.PhoneLeg.SimulatedHelperTest do
  @moduledoc """
  The real `PhoneLeg` runs the eval harness's simulated phone helper
  (`benchmark/bin/fermix-sip-sim`, the one a development build's eval wiring
  spawns in place of `fermix-sip`) through whole calls, spawned as the leg
  spawns every helper: no arguments, an empty environment, its own process
  group, through the disclaim shim on macOS. The test is the simulated
  helper's carrier: a loopback listener that takes the helper's upgrade to
  its carrier connection and says, one JSON object a line, what a carrier
  would (the simulator's own vocabulary, `benchmark/bin/evallib/grok_sim.py`).
  Every event the leg reports was read by the leg's own codec, so a line the
  simulated helper wrote off the protocol would end the leg as a crash.

  Every number and credential is invented; nothing leaves loopback.
  """

  use ExUnit.Case, async: true

  alias FermixCore.PhoneCalls.PhoneLeg
  alias FermixCore.PhoneCalls.PhoneLeg.Dial

  # Each wait is on an OS process the leg spawned: at least the 10 s a loaded
  # runner may need.
  @arrival_ms 10_000
  # The helper is Python's to start, and a CI runner has taken longer than the
  # leg's own ten seconds for that. No test here is about that limit.
  @start_ms 45_000
  @sip_simulator Path.expand("../../../../../../benchmark/bin/fermix-sip-sim", __DIR__)
  @played Base.encode64(:binary.copy(<<0x55>>, 160))

  setup do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, packet: :line, active: false, ip: {127, 0, 0, 1}])

    on_exit(fn -> :gen_tcp.close(listener) end)
    {:ok, port} = :inet.port(listener)

    {:ok, leg} =
      PhoneLeg.start_link(
        owner: self(),
        binary_path: @sip_simulator,
        hello_timeout_ms: @start_ms
      )

    %{listener: listener, port: port, leg: leg}
  end

  test "a call the far side ends: ringing, the answer, the line's clock, a key, the hang-up",
       ctx do
    carrier = dial!(ctx)
    say!(carrier, ~s({"carrier":"trying"}))
    assert_receive {:phone_leg, _leg, {:trying, call_id}}, @arrival_ms
    assert call_id =~ ~r/\A[0-9a-f]{32}\z/
    say!(carrier, ~s({"carrier":"ringing"}))
    assert_receive {:phone_leg, _leg, :ringing}, @arrival_ms
    say!(carrier, ~s({"carrier":"answered"}))
    assert_receive {:phone_leg, _leg, :answered}, @arrival_ms

    # The helper is the call's clock: a frame of the line every 20 ms from the
    # answer on, each one the leg's codec took.
    for _tick <- 1..3, do: assert_receive({:phone_leg, _leg, {:audio, _frame}}, @arrival_ms)
    :ok = PhoneLeg.play(ctx.leg, @played)

    :ok = PhoneLeg.press(ctx.leg, "k1", "2")
    assert %{"op" => "key", "key" => "2"} = heard!(carrier)
    assert_receive {:phone_leg, _leg, {:key_sent, "k1"}}, @arrival_ms

    say!(carrier, ~s({"carrier":"bye"}))

    assert_receive {:phone_leg, _leg,
                    {:ended, %{by: :remote, acknowledged: true, duration_ms: duration}}},
                   @arrival_ms

    assert duration >= 0
    assert_receive {:phone_leg, _leg, {:down, :finished}}, @arrival_ms
  end

  test "Fermix's hang-up reaches the carrier, and its answer is the acknowledged end", ctx do
    carrier = dial!(ctx)
    say!(carrier, ~s({"carrier":"trying"}))
    say!(carrier, ~s({"carrier":"answered"}))
    assert_receive {:phone_leg, _leg, :answered}, @arrival_ms

    :ok = PhoneLeg.hangup(ctx.leg)
    assert %{"op" => "hangup"} = heard!(carrier)
    say!(carrier, ~s({"carrier":"ok"}))

    assert_receive {:phone_leg, _leg, {:ended, %{by: :local, acknowledged: true}}},
                   @arrival_ms

    assert_receive {:phone_leg, _leg, {:down, :finished}}, @arrival_ms
  end

  test "a carrier that refuses the request is the call's failure, in its words and status",
       ctx do
    carrier = dial!(ctx)
    say!(carrier, ~s({"carrier":"trying"}))
    say!(carrier, ~s({"carrier":"rejected","status":486,"detail":"The called number is busy."}))

    assert_receive {:phone_leg, _leg,
                    {:failed,
                     %{
                       sent: true,
                       status: 486,
                       reason: :rejected,
                       detail: "The called number is busy."
                     }}},
                   @arrival_ms

    assert_receive {:phone_leg, _leg, {:down, :finished}}, @arrival_ms
  end

  test "a carrier connection lost after the request left leaves the call's placement unknown",
       ctx do
    carrier = dial!(ctx)
    say!(carrier, ~s({"carrier":"trying"}))
    assert_receive {:phone_leg, _leg, {:trying, _call_id}}, @arrival_ms
    :ok = :gen_tcp.close(carrier)

    assert_receive {:phone_leg, _leg,
                    {:failed, %{sent: true, status: nil, reason: :connection_lost}}},
                   @arrival_ms

    assert_receive {:phone_leg, _leg, {:down, :finished}}, @arrival_ms
  end

  # The real carrier's address is never dialed: the simulated helper reaches a
  # loopback carrier only, and says so as a request that never left.
  test "a dial naming the real carrier and its address-discovery server sends nothing", ctx do
    dial = %{
      dial(ctx.port)
      | server: %{host: "sip.telnyx.com", port: 5061},
        stun: %{host: "stun.telnyx.com", port: 3478}
    }

    :ok = PhoneLeg.dial(ctx.leg, dial)

    assert_receive {:phone_leg, _leg, {:failed, %{sent: false, reason: :unreachable}}},
                   @start_ms

    assert_receive {:phone_leg, _leg, {:down, :finished}}, @arrival_ms
    assert {:error, :timeout} = :gen_tcp.accept(ctx.listener, 0)
  end

  # Dials the stand-in carrier and takes the helper's carrier connection: its
  # upgrade request, the answer to it, and the call request it carries.
  defp dial!(ctx) do
    :ok = PhoneLeg.dial(ctx.leg, dial(ctx.port))
    assert_receive {:phone_leg, _leg, {:dialed, os_pid}}, @start_ms
    assert is_integer(os_pid)
    {:ok, carrier} = :gen_tcp.accept(ctx.listener, @arrival_ms)
    assert {:ok, "GET /v1/sim/carrier HTTP/1.1\r\n"} = :gen_tcp.recv(carrier, 0, @arrival_ms)
    assert "fermix-sim-carrier" in upgrade_headers(carrier)

    :ok =
      :gen_tcp.send(
        carrier,
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: fermix-sim-carrier\r\n" <>
          "Connection: Upgrade\r\n\r\n"
      )

    assert %{
             "op" => "dial",
             "destination" => "+12125550147",
             "caller_number" => "+16465550108",
             "username" => "invented-trunk-user",
             "password" => "invented-trunk-password"
           } = heard!(carrier)

    carrier
  end

  # The upgrade request's headers, read to its blank line (a bounded read).
  defp upgrade_headers(carrier) do
    Enum.reduce_while(1..32, [], fn _line, seen ->
      case :gen_tcp.recv(carrier, 0, @arrival_ms) do
        {:ok, "\r\n"} -> {:halt, seen}
        {:ok, "Upgrade: " <> value} -> {:cont, [String.trim(value) | seen]}
        {:ok, _other} -> {:cont, seen}
      end
    end)
  end

  defp say!(carrier, line), do: :ok = :gen_tcp.send(carrier, line <> "\n")

  defp heard!(carrier) do
    {:ok, line} = :gen_tcp.recv(carrier, 0, @arrival_ms)
    Jason.decode!(line)
  end

  defp dial(port) do
    %Dial{
      server: %{host: "127.0.0.1", port: port},
      destination: "+12125550147",
      caller_number: "+16465550108",
      username: "invented-trunk-user",
      password: "invented-trunk-password",
      max_call_ms: 60_000
    }
  end
end
