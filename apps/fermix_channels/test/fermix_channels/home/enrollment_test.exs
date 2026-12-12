defmodule FermixChannels.Home.EnrollmentTest do
  # M75 §7.1 through a real primary session: the enrollment window behind
  # Mobile.Session's prelude branch, real Noise IKpsk2 from Mobile.Rail.
  use ExUnit.Case, async: true

  alias FermixChannels.Home.Enrollment
  alias FermixChannels.Mobile.Noise
  alias FermixChannels.Mobile.Rail
  alias FermixChannels.Test.DesktopRail
  alias FermixChannels.Test.HomeMove
  alias FermixCore.Home.Candidate
  alias FermixCore.Home.Candidates
  alias FermixCore.Home.DeviceLocal
  alias FermixCore.Home.EnrollmentCode
  alias FermixCore.Management.Copy

  setup do
    primary = HomeMove.primary!()
    {:ok, %{code: code}} = Enrollment.open(primary.enrollment)
    %{primary: primary, code: code}
  end

  test "the code names this primary, and opening another replaces it", ctx do
    {:ok, facts} = EnrollmentCode.decode(ctx.code)
    assert facts.gateway_pk == ctx.primary.gateway.public
    assert facts.node_id == ctx.primary.node_id
    assert facts.name == "studio-mac"
    assert facts.expires_at == DateTime.add(HomeMove.now(), 1_800, :second)
    assert [%{"url" => "https://" <> _host, "quic_port" => _port} | _rest] = facts.relays

    {:ok, %{code: second}} = Enrollment.open(ctx.primary.enrollment)
    {:ok, replaced} = EnrollmentCode.decode(second)
    refute replaced.secret == facts.secret

    # The first code's secret no longer completes a handshake.
    assert {:error, {:handshake, _reason}} = open_enrollment(ctx.primary, ctx.code)

    {:ok, rail} = open_enrollment(ctx.primary, second)
    :ok = Rail.send_event(rail, "ping", %{})
    assert_receive {:rail, ^rail, {:event, %{"t" => "pong"}, _bytes}}, 10_000
  end

  test "a candidate with the code enrolls once; the window is burned", ctx do
    home = HomeMove.candidate_home!(ctx.code)
    {:ok, rail} = open_enrollment(ctx.primary, ctx.code, home)
    # What a host says of its instance is no field of the request: an older
    # host's is neither checked nor kept.
    :ok = Rail.send_event(rail, "enroll_request", Map.put(request(home), "instance", instance()))

    assert_receive {:rail, ^rail, {:event, %{"t" => "enroll_accepted"} = accepted, _bytes}},
                   10_000

    assert accepted["primary_name"] == "studio-mac"
    assert_receive {:rail, ^rail, {:closed, {:remote, 1000, "enrolled"}}}, 10_000

    {:ok, [record]} = Candidates.list(ctx.primary.root, HomeMove.now())
    {:ok, noise} = Candidate.noise_keypair(home)
    {:ok, pair} = Candidate.recipient_pair(home)
    assert record.candidate_id == accepted["candidate_id"]
    assert record.name == "north-box"
    assert record.noise_pk == noise.public
    assert record.recipient == pair.public_key
    assert record.addrs == []
    assert record.home_format == nil
    refute Map.has_key?(record, :instance)
    assert Bitwise.band(File.stat!(Candidates.path(ctx.primary.root)).mode, 0o777) == 0o600

    assert %{state: :used} = Enrollment.status(ctx.primary.enrollment)

    # Another host with the same code is refused.
    other = HomeMove.candidate_home!(ctx.code)
    {:ok, again} = open_enrollment(ctx.primary, ctx.code, other)
    :ok = Rail.send_event(again, "enroll_request", request(other))
    assert_refused(again, "enrollment_used", "enrollment used")
    assert {:ok, [_one]} = Candidates.list(ctx.primary.root, HomeMove.now())
  end

  test "a server's address hints are kept with its candidate record", ctx do
    home = HomeMove.candidate_home!(ctx.code)
    {:ok, rail} = open_enrollment(ctx.primary, ctx.code, home)
    hints = ["100.101.102.103:4033", "[fd7a:115c:a1e0::9]:4033"]

    :ok =
      Rail.send_event(
        rail,
        "enroll_request",
        put_in(request(home), ["candidate", "addrs"], hints)
      )

    assert_receive {:rail, ^rail, {:event, %{"t" => "enroll_accepted"}, _bytes}}, 10_000
    assert {:ok, [%{addrs: ^hints}]} = Candidates.list(ctx.primary.root, HomeMove.now())
  end

  # M97 D16: the home format the candidate reads is kept for the move's
  # review; an engine before home formats says none.
  test "a candidate's home format is kept with its record, and none when it said none", ctx do
    home = HomeMove.candidate_home!(ctx.code)
    {:ok, rail} = open_enrollment(ctx.primary, ctx.code, home)

    :ok =
      Rail.send_event(rail, "enroll_request", put_in(request(home), ["host", "home_format"], 4))

    assert_receive {:rail, ^rail, {:event, %{"t" => "enroll_accepted"}, _bytes}}, 10_000
    assert {:ok, [%{home_format: 4}]} = Candidates.list(ctx.primary.root, HomeMove.now())
  end

  test "a candidate whose enroll_accepted was lost hears it again, as the same candidate",
       ctx do
    home = HomeMove.candidate_home!(ctx.code)
    {:ok, rail} = open_enrollment(ctx.primary, ctx.code, home)
    :ok = Rail.send_event(rail, "enroll_request", request(home))

    assert_receive {:rail, ^rail, {:event, %{"t" => "enroll_accepted"} = first, _bytes}},
                   10_000

    # The answer never reached it: it dials again with the same key.
    {:ok, again} = open_enrollment(ctx.primary, ctx.code, home)
    :ok = Rail.send_event(again, "enroll_request", request(home))

    assert_receive {:rail, ^again, {:event, %{"t" => "enroll_accepted"} = second, _bytes}},
                   10_000

    assert second["candidate_id"] == first["candidate_id"]
    assert {:ok, [_one]} = Candidates.list(ctx.primary.root, HomeMove.now())
  end

  test "the window outlives an engine restart, kept private and on this machine", ctx do
    enrollment = ctx.primary.enrollment
    old = Process.whereis(enrollment)
    :ok = GenServer.stop(enrollment)
    HomeMove.await(fn -> (pid = Process.whereis(enrollment)) && pid != old && pid end)

    assert %{state: :open} = Enrollment.status(enrollment)
    file = Path.join([ctx.primary.root, "mobile", "enrollment.json"])
    assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600
    assert DeviceLocal.excluded?("mobile/enrollment.json")

    home = HomeMove.candidate_home!(ctx.code)
    {:ok, rail} = open_enrollment(ctx.primary, ctx.code, home)
    :ok = Rail.send_event(rail, "enroll_request", request(home))
    assert_receive {:rail, ^rail, {:event, %{"t" => "enroll_accepted"}, _bytes}}, 10_000
  end

  test "a window past its thirty minutes refuses by name", ctx do
    HomeMove.advance!(ctx.primary, 1_800)
    {:ok, rail} = open_enrollment(ctx.primary, ctx.code)
    :ok = Rail.send_event(rail, "ping", %{})
    assert_refused(rail, "enrollment_expired", "enrollment expired")
    assert %{state: :expired} = Enrollment.status(ctx.primary.enrollment)
  end

  test "four held candidates are the limit", ctx do
    for n <- 1..4 do
      {:ok, _record} = Candidates.add(ctx.primary.root, held("box-#{n}"), HomeMove.now())
    end

    home = HomeMove.candidate_home!(ctx.code)
    {:ok, rail} = open_enrollment(ctx.primary, ctx.code, home)
    :ok = Rail.send_event(rail, "enroll_request", request(home))
    assert_refused(rail, "enrollment_limit", "enrollment limit")
  end

  test "a wrong secret is closed at its first frame, and nothing is burned", ctx do
    {:ok, facts} = EnrollmentCode.decode(ctx.code)
    {:ok, forged} = EnrollmentCode.encode(%{facts | secret: :binary.copy(<<1>>, 32)})

    # IKpsk2 mixes the PSK into the responder's reply, so the initiator is the
    # one that can tell first: a forger's handshake does not complete.
    assert {:error, {:handshake, _reason}} = open_enrollment(ctx.primary, forged)
    assert %{state: :open} = Enrollment.status(ctx.primary.enrollment)

    home = HomeMove.candidate_home!(ctx.code)
    {:ok, rail} = open_enrollment(ctx.primary, ctx.code, home)
    :ok = Rail.send_event(rail, "enroll_request", request(home))
    assert_receive {:rail, ^rail, {:event, %{"t" => "enroll_accepted"}, _bytes}}, 10_000
  end

  test "a primary with no window serves no enrollment prelude" do
    fresh = HomeMove.primary!()
    {:ok, code} = EnrollmentCode.encode(code_facts(fresh))
    assert {:error, {:remote, 1002, "mobile protocol error"}} = open_enrollment(fresh, code)
  end

  test "the session answers ping while the candidate takes its time", ctx do
    {:ok, rail} = open_enrollment(ctx.primary, ctx.code)
    :ok = Rail.send_event(rail, "ping", %{})
    assert_receive {:rail, ^rail, {:event, %{"t" => "pong"}, _bytes}}, 10_000
  end

  test "the candidate process enrolls, drops the code and waits a day", ctx do
    home = HomeMove.candidate_home!(ctx.code)
    hints = ["100.101.102.103:4033"]
    _candidate = HomeMove.start_candidate!(home, ctx.primary, hints: fn -> hints end)

    state = HomeMove.await_phase(home, "enrolled")
    assert "cand-" <> _id = state["candidate_id"]
    # Its own endpoint's hints, as it read them when it enrolled.
    assert {:ok, [%{addrs: ^hints}]} = Candidates.list(ctx.primary.root, HomeMove.now())
    assert state["listen_until"] == "2031-05-05T10:00:00Z"
    refute File.exists?(Candidate.path(home, "code"))
    assert_receive {:scheduled, :listen_end, 86_400_000}, 10_000
  end

  # The window the candidate enrolled into stays in its state once the code
  # is gone, so the server's command run again with that code is refused
  # while the server waits for its move.
  test "the candidate keeps the window it enrolled into once it enrolled", ctx do
    {:ok, facts} = EnrollmentCode.decode(ctx.code)
    window = :crypto.hash(:sha256, facts.secret) |> Base.url_encode64(padding: false)
    home = HomeMove.candidate_home!(ctx.code)
    assert {:ok, %{"phase" => "enrolling", "window" => ^window}} = Candidate.read_state(home)

    _candidate = HomeMove.start_candidate!(home, ctx.primary)

    state = HomeMove.await_phase(home, "enrolled")
    assert state["window"] == window
    refute File.exists?(Candidate.path(home, "code"))
  end

  test "the candidate process ends its enrollment on a refusal, by name, dropping the code",
       ctx do
    HomeMove.advance!(ctx.primary, 1_800)
    home = HomeMove.candidate_home!(ctx.code)
    _candidate = HomeMove.start_candidate!(home, ctx.primary)

    state = HomeMove.await_phase(home, "failed")
    assert state["sentence"] == "The enrollment code expired at studio-mac; open a new one there."
    refute File.exists?(Candidate.path(home, "code"))
  end

  # Remote reach sleeps until something needs it: the first code after a
  # start wakes it and waits, rather than refusing a first try.
  test "a rail asleep is woken and waited for, and the code opens once it is ready", ctx do
    rail = start_supervised!({HomeMove.WakingRail, self()})
    suffix = System.unique_integer([:positive])

    enrollment =
      start_supervised!(
        {Enrollment,
         [
           name: :"enrollment_waking_#{suffix}",
           home: ctx.primary.root,
           helper: rail,
           device_store: ctx.primary.store,
           host_name: fn -> {:ok, "studio-mac"} end,
           status_changed: fn -> :ok end
         ] ++ HomeMove.served()}
      )

    opening = Task.async(fn -> Enrollment.open(enrollment) end)
    assert_receive {:awaited, ^rail}, 10_000
    HomeMove.WakingRail.wake(rail, %{state: :ready, endpoint_id: ctx.primary.node_id})

    assert {:ok, %{code: code}} = Task.await(opening, 15_000)
    assert {:ok, %{node_id: node_id}} = EnrollmentCode.decode(code)
    assert node_id == ctx.primary.node_id
  end

  test "a rail still starting past the wait is refused in its own sentence" do
    rail = start_supervised!({HomeMove.WakingRail, self()})
    suffix = System.unique_integer([:positive])

    enrollment =
      start_supervised!(
        {Enrollment,
         [name: :"enrollment_slow_#{suffix}", home: home!(), helper: rail, rail_wait_ms: 100] ++
           HomeMove.served()}
      )

    assert {:error, {:unavailable, sentence}} = Enrollment.open(enrollment)

    assert sentence ==
             "Remote reach did not start within 10 seconds, so Fermix opened no code. Open " <>
               "it again in a minute; Doctor says why if remote reach still does not start."

    assert Copy.summary_violations(sentence) == []
    assert Enrollment.status(enrollment) == nil
  end

  # The window has the transport aligned to it before it asks for the rail,
  # so one still off then could not start, whatever the phone's switches say:
  # the refusal names no setting of a phone's.
  test "no code is opened while the rail is not running" do
    rail = start_supervised!({HomeMove.RailStatus, %{state: :off}})
    suffix = System.unique_integer([:positive])

    enrollment =
      start_supervised!(
        {Enrollment,
         [name: :"enrollment_off_#{suffix}", home: home!(), helper: rail] ++ HomeMove.served()}
      )

    assert {:error, {:unavailable, sentence}} = Enrollment.open(enrollment)
    assert sentence == "Remote reach is not running, so Fermix opened no code; Doctor says why."
    assert Copy.summary_violations(sentence) == []
    assert Enrollment.status(enrollment) == nil
  end

  # A computer reaches the primary only by the rail, so the window is among
  # what the device transport serves (`Mobile.Served`), with the phone channel
  # on or off. It says whether it admits, and has the transport aligned.
  describe "the window and the device transport" do
    test "opening a code says it admits and waits for the transport before the rail" do
      test = self()
      # A home that never opened a code: nothing says it admits yet.
      fresh = HomeMove.primary!()
      home = fresh.root
      rail = start_supervised!({HomeMove.WakingRail, self()})
      suffix = System.unique_integer([:positive])

      enrollment =
        start_supervised!(
          {Enrollment,
           name: :"enrollment_served_#{suffix}",
           home: home,
           helper: rail,
           device_store: fresh.store,
           host_name: fn -> {:ok, "studio-mac"} end,
           status_changed: fn -> :ok end,
           serve: fn ->
             send(test, {:serve, Enrollment.admitting?(home)})
             {:ok, %{transport: true, rail: true}}
           end,
           served_changed: fn ->
             send(test, {:served_changed, Enrollment.admitting?(home)}) && :ok
           end}
        )

      # Its start said the home admits nobody.
      assert_receive {:served_changed, false}
      refute Enrollment.admitting?(home)

      opening = Task.async(fn -> Enrollment.open(enrollment) end)

      # The transport is asked first, already told the window admits: its
      # starts read that, and the rail is only then waited for.
      assert_receive {:serve, true}
      assert_receive {:awaited, ^rail}, 10_000
      HomeMove.WakingRail.wake(rail, %{state: :ready, endpoint_id: fresh.node_id})

      assert {:ok, %{code: _code}} = Task.await(opening, 15_000)
      assert Enrollment.admitting?(home)
      assert_receive {:served_changed, true}
    end

    test "a window that ends admits no more, and the transport is aligned to that" do
      test = self()

      primary =
        HomeMove.primary!(
          served_changed: fn -> send(test, :served_changed) && :ok end,
          schedule: fn message, _ms -> send(test, {:scheduled, message}) end
        )

      # A home that never opened a code admits nobody.
      refute Enrollment.admitting?(primary.root)

      {:ok, %{code: _code}} = Enrollment.open(primary.enrollment)
      assert Enrollment.admitting?(primary.root)
      assert_receive :served_changed

      :ok = Enrollment.withdraw(primary.enrollment)
      refute Enrollment.admitting?(primary.root)
      assert_receive :served_changed

      # One that runs out ends the same way.
      {:ok, %{expires_at: expires_at}} = Enrollment.open(primary.enrollment)
      assert Enrollment.admitting?(primary.root)
      Agent.update(primary.clock, fn _now -> expires_at end)
      send(Process.whereis(primary.enrollment), {:expire, expires_at})
      assert Enrollment.status(primary.enrollment).state == :expired
      refute Enrollment.admitting?(primary.root)
    end

    test "a code that could not be made leaves the window as it stood" do
      test = self()
      home = home!()
      rail = start_supervised!({HomeMove.RailStatus, %{state: :failed, failure: "no relay"}})
      suffix = System.unique_integer([:positive])

      enrollment =
        start_supervised!(
          {Enrollment,
           name: :"enrollment_unserved_#{suffix}",
           home: home,
           helper: rail,
           serve: fn -> {:error, :not_ready} end,
           served_changed: fn ->
             send(test, {:served_changed, Enrollment.admitting?(home)}) && :ok
           end}
        )

      # Its start said it admits nobody.
      assert_receive {:served_changed, false}

      assert {:error, {:unavailable, _sentence}} = Enrollment.open(enrollment)
      assert_receive {:served_changed, false}
      refute Enrollment.admitting?(home)
    end
  end

  # The refusal is a sentence an owner reads, in Always On too (a create
  # keeps it as its failure), so the rail's own failure words, with its
  # relays, versions and keys, stay in the log and Doctor.
  test "a failed rail opens no code, in plain words that carry none of its own" do
    failure = "the helper runs iroh 1.3.0, the relays run 1.2.0"
    rail = start_supervised!({HomeMove.RailStatus, %{state: :failed, failure: failure}})
    suffix = System.unique_integer([:positive])

    enrollment =
      start_supervised!(
        {Enrollment,
         [name: :"enrollment_failed_#{suffix}", home: home!(), helper: rail] ++
           HomeMove.served()}
      )

    assert {:error, {:unavailable, sentence}} = Enrollment.open(enrollment)
    refute sentence =~ failure
    assert Copy.violations(sentence, :prose) == []
    assert Copy.summary_violations(sentence) == []
  end

  # A home of a test's own, for a window that reads no primary's.
  defp home! do
    home = FermixTestSupport.SafeRm.make_tmp_dir!("enrollment-window")
    on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(home) end)
    home
  end

  defp open_enrollment(primary, code, home \\ nil) do
    {:ok, facts} = EnrollmentCode.decode(code)

    keypair =
      if home,
        do: elem(Candidate.noise_keypair(home), 1),
        else: Noise.generate_keypair()

    Rail.open(
      %{node_id: facts.node_id, relays: facts.relays, relays_rev: facts.relays_rev},
      :ikpsk2_enroll,
      static_keypair: keypair,
      remote_static: facts.gateway_pk,
      psk: facts.secret,
      connect: DesktopRail.bridge_connect(primary.bridge_socket)
    )
  end

  defp assert_refused(rail, code, close) do
    assert_receive {:rail, ^rail, {:event, %{"t" => "error", "code" => ^code}, _bytes}}, 10_000
    assert_receive {:rail, ^rail, {:closed, {:remote, 4003, ^close}}}, 10_000
  end

  defp request(home) do
    {:ok, pair} = Candidate.recipient_pair(home)
    iroh = File.read!(Candidate.path(home, "mobile/iroh_key"))
    {public, _secret} = :crypto.generate_key(:eddsa, :ed25519, iroh)

    %{
      "host" => %{
        "name" => "north-box",
        "os" => "linux",
        "arch" => "aarch64",
        "version" => "9.9.9"
      },
      "candidate" => %{
        "node_id" => Base.encode16(public, case: :lower),
        "relays" => [%{"url" => "https://eu1.relay.invalid/", "quic_port" => 7842}],
        "recipient" => Base.encode64(pair.public_key)
      }
    }
  end

  defp code_facts(primary) do
    %{
      secret: :binary.copy(<<9>>, 32),
      gateway_pk: primary.gateway.public,
      node_id: primary.node_id,
      relays: [%{"url" => "https://eu1.relay.invalid/", "quic_port" => 7842}],
      relays_rev: "0123456789abcdef",
      name: "studio-mac",
      expires_at: ~U[2031-05-04 10:10:00Z]
    }
  end

  defp instance do
    %{
      "provider" => "hetzner",
      "instance_id" => "61839204",
      "region" => "fsn1"
    }
  end

  defp held(name) do
    %{
      name: name,
      os: "linux",
      arch: "aarch64",
      version: "9.9.9",
      node_id: String.duplicate("ab", 32),
      relays: [%{"url" => "https://eu1.relay.invalid/", "quic_port" => 7842}],
      noise_pk: :binary.copy(<<1>>, 32),
      recipient: :binary.copy(<<2>>, 32),
      snapshots: nil
    }
  end
end
