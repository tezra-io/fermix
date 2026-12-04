defmodule FermixChannels.Mobile.ServedTest do
  # Whom the device transport serves: the three answers, read from a config
  # and a home of the test's own, and the process that aligns one change at a
  # time.
  #
  # async: false — one test asserts a line the log does NOT hold, and an async
  # module's captured log also holds other modules' lines.
  use ExUnit.Case, async: false

  alias FermixChannels.Home.Enrollment
  alias FermixChannels.Mobile.DeviceStore
  alias FermixChannels.Mobile.Served
  alias FermixChannels.Test.HomeMove
  alias FermixCore.Home.Candidates
  alias FermixTestSupport.SafeRm

  setup do
    home = SafeRm.make_tmp_dir!("mobile-served")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    %{home: home}
  end

  describe "phones" do
    test "are served while their channel is on, and on the rail while its reach is too" do
      refute Served.phones?([])
      refute Served.phones?(enabled: false, iroh: true)
      assert Served.phones?(enabled: true)

      # Reach from anywhere is on unless set off, and is nothing without the channel.
      assert Served.remote_phones?(enabled: true)
      assert Served.remote_phones?(enabled: true, iroh: true)
      refute Served.remote_phones?(enabled: true, iroh: false)
      refute Served.remote_phones?(enabled: false, iroh: true)
    end
  end

  describe "the home's computers" do
    test "a home with no computer, candidate or open window has none", %{home: home} do
      refute Served.computers?(home)

      # A phone is no computer.
      {:ok, _phone} = DeviceStore.add(device("11111111-1111-4111-8111-111111111111"), root: home)
      refute Served.computers?(home)
    end

    test "a paired computer is one, connected or not", %{home: home} do
      {:ok, _computer} =
        DeviceStore.add(computer("22222222-2222-4222-8222-222222222222"), root: home)

      assert Served.computers?(home)
    end

    test "a server the home holds as a candidate is one", %{home: home} do
      {:ok, _record} = Candidates.add(home, candidate(), DateTime.utc_now())
      assert Served.computers?(home)
    end

    test "a window that can still admit one is one, and one that ended is not" do
      primary = HomeMove.primary!()
      refute Served.computers?(primary.root)

      {:ok, %{code: _code}} = Enrollment.open(primary.enrollment)
      assert Served.computers?(primary.root)

      :ok = Enrollment.withdraw(primary.enrollment)
      refute Served.computers?(primary.root)
    end

    # A store that cannot be read cannot say it holds no computer, so the
    # subtree starts, and its own admission refuses the store by name.
    test "a trust store that cannot be read counts as one", %{home: home} do
      mobile = Path.join(home, "mobile")
      File.mkdir_p!(mobile)
      File.chmod!(mobile, 0o700)
      File.write!(DeviceStore.store_path(home), "not a trust store = [")
      File.chmod!(DeviceStore.store_path(home), 0o600)

      assert {:error, _reason} = DeviceStore.list(root: home)
      assert Served.computers?(home)
    end
  end

  describe "what runs" do
    # The rule the whole transport follows, over every case of its three answers.
    test "the subtree while anyone is served, the rail for a phone from anywhere or a computer",
         %{home: home} do
      for enabled <- [false, true], iroh <- [false, true] do
        config = [enabled: enabled, iroh: iroh]
        assert Served.anyone?(home, config) == enabled
        assert Served.rail?(home, config) == (enabled and iroh)
      end

      {:ok, _computer} =
        DeviceStore.add(computer("22222222-2222-4222-8222-222222222222"), root: home)

      # A computer keeps both up whatever the phone's switches say.
      for enabled <- [false, true], iroh <- [false, true] do
        config = [enabled: enabled, iroh: iroh]
        assert Served.anyone?(home, config)
        assert Served.rail?(home, config)
        assert Served.remote_phones?(config) == (enabled and iroh)
      end
    end

    test "a start reads its switch, and one given none always starts" do
      assert Served.starts?([])
      assert Served.starts?(switch: fn -> true end)
      refute Served.starts?(switch: fn -> false end)
      # Anything but true is no: a switch never starts a child by accident.
      refute Served.starts?(switch: fn -> :yes end)
      assert_raise ArgumentError, fn -> Served.starts?(switch: :on) end
    end
  end

  describe "the process" do
    test "aligns for the caller that waits, and for the one that does not" do
      test = self()

      served =
        start_supervised!(
          {Served,
           name: nil,
           align: fn ->
             send(test, :aligned)
             {:ok, %{transport: true, rail: false}}
           end}
        )

      assert {:ok, %{transport: true, rail: false}} = Served.align(served)
      assert_receive :aligned

      assert :ok = Served.changed(served)
      assert_receive :aligned
    end

    # Two changes at once must not leave the transport at the older answer:
    # each alignment runs to its end before the next reads anything.
    test "runs one alignment at a time" do
      test = self()

      served =
        start_supervised!(
          {Served,
           name: nil,
           align: fn ->
             send(test, {:aligning, self()})

             receive do
               :go -> {:ok, %{transport: true, rail: true}}
             end
           end}
        )

      first = Task.async(fn -> Served.align(served) end)
      assert_receive {:aligning, ^served}
      :ok = Served.changed(served)
      refute_receive {:aligning, ^served}, 50

      send(served, :go)
      assert {:ok, _alignment} = Task.await(first)
      assert_receive {:aligning, ^served}
      send(served, :go)
    end

    test "a subtree that is not registered is no error of a change's; another failure is logged" do
      import ExUnit.CaptureLog

      answers = start_supervised!({Agent, fn -> {:error, :not_ready} end})
      served = start_supervised!({Served, name: nil, align: fn -> Agent.get(answers, & &1) end})
      failure = "the device transport could not be aligned"

      # Its own line alone is refuted: whatever else the daemon's tree says
      # meanwhile is no business of this change's.
      refute capture_log(fn ->
               :ok = Served.changed(served)
               :sys.get_state(served)
             end) =~ failure

      Agent.update(answers, fn _ -> {:error, {FermixChannels.Mobile.Iroh, :eaddrinuse}} end)

      assert capture_log(fn ->
               :ok = Served.changed(served)
               :sys.get_state(served)
             end) =~ failure
    end
  end

  defp device(device_id) do
    %{
      device_id: device_id,
      name: "Pixel",
      model: "Google Pixel 9 Pro",
      noise_pk: :crypto.strong_rand_bytes(32),
      push_token: nil,
      created_at: ~U[2026-09-01 12:00:00Z],
      last_seen: nil,
      apns_key_salt: :crypto.strong_rand_bytes(32)
    }
  end

  defp computer(device_id) do
    device_id
    |> device()
    |> Map.drop([:push_token, :apns_key_salt])
    |> Map.merge(%{name: "Studio Mac", kind: :desktop, platform: "macos", backups: false})
  end

  defp candidate do
    %{
      name: "north-box",
      os: "linux",
      arch: "aarch64",
      version: "0.21.0",
      node_id: String.duplicate("ab", 32),
      relays: [%{"url" => "https://us1.relay.fermix.ai/", "quic_port" => 7842}],
      noise_pk: :crypto.strong_rand_bytes(32),
      recipient: :crypto.strong_rand_bytes(32),
      snapshots: nil
    }
  end
end
