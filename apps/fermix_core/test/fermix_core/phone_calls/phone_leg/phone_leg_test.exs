defmodule FermixCore.PhoneCalls.PhoneLegTest do
  # PhoneLeg against a fake fermix-sip: a small Perl script, written for each
  # test, that speaks the helper protocol the way the test sets it up and
  # writes every op it reads to a log the test inspects.
  #
  # async: false, because one test asserts what the log does not hold.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.PhoneCalls.PhoneLeg
  alias FermixCore.PhoneCalls.PhoneLeg.Dial
  alias FermixCore.PhoneCalls.PhoneLeg.Protocol

  @moduletag :tmp_dir
  # What the fake says is a Perl process's work, which on a loaded runner can
  # take longer than the suite's 2 s: every wait on the fake takes this bound.
  @helper_ms 10_000
  @poll_ms 20
  # The leg's timers in these tests: none fires by itself, and a test that
  # needs one delivers its expiry by hand.
  @never_ms 3_600_000
  @password "invented-trunk-password-9Kd"
  @heard Base.encode64(:binary.copy(<<0xFF>>, 160))
  @played Base.encode64(:binary.copy(<<0x7F>>, 160))
  @marker Base.encode64(:binary.copy(<<0x00>>, 160))

  @hello ~s({"event":"hello","protocol_version":1,"helper_version":"0.1.0"})
  @trying ~s({"event":"trying","call_id":"invented-call-id-1"})
  @ringing ~s({"event":"ringing"})
  @answered ~s({"event":"answered"})
  @ended_local ~s({"event":"ended","by":"local","acknowledged":true,"duration_ms":1200})
  @ended_remote ~s({"event":"ended","by":"remote","acknowledged":true,"duration_ms":4100})
  @withdrawn ~s({"event":"ended","by":"local","acknowledged":true,"duration_ms":0})

  setup %{tmp_dir: dir} do
    %{
      log: Path.join(dir, "ops.log"),
      seen: Path.join(dir, "seen.txt"),
      eof: Path.join(dir, "eof.txt"),
      hung_up: Path.join(dir, "hung_up.txt"),
      go: Path.join(dir, "go")
    }
  end

  # The fake: writes the names of its environment and its argument count to
  # `seen`, waits for `go` if asked, says `hello` and `after_hello`, then exits
  # 0 at once on `exit_after_hello`, else logs each op it reads. A dial gets `on_dial`, then `after_dial`: `:read` on,
  # `{:exit, code}`, `:close_stdin` (closed before `on_dial` is said, so the
  # daemon's next write meets a closed pipe) or `:stop_reading`. An audio op is
  # echoed as an audio event, a key op answered `key_sent`, and a hang-up gets
  # `on_hangup`: `{lines, exit_code}`, or `{:keep_reading, lines}` to ignore it.
  #
  # End of stdin is recorded in `eof`. Then, `on_eof: :exit` (the default),
  # the fake takes 200 ms to hang up, as a helper ending its call would,
  # records `hung_up` and exits 0; `on_eof: :linger` stays up 30 s, so only
  # the leg killing its group ends it within a test's bound.
  defp fake(ctx, opts \\ []) do
    after_dial = Keyword.get(opts, :after_dial, :read)

    script = """
    #!/usr/bin/perl
    use strict; use warnings;
    $| = 1;
    open(my $log, '>>', q{#{ctx.log}}) or die;
    $log->autoflush(1);
    open(my $seen, '>', q{#{ctx.seen}}) or die;
    print $seen join(",", sort keys %ENV) . "\\n" . scalar(@ARGV);
    close($seen);
    #{if Keyword.get(opts, :wait_for_go, false), do: wait_for(ctx.go), else: ""}
    #{say(List.wrap(Keyword.get(opts, :hello, @hello)) ++ Keyword.get(opts, :after_hello, []))}
    #{after_hello(opts)}
    while (my $line = <STDIN>) {
      print $log $line;
      if ($line =~ /^\\{"op":"dial"/) {
        #{if after_dial == :close_stdin, do: "close(STDIN);", else: ""}
        #{say(Keyword.get(opts, :on_dial, [@trying, @ringing, @answered]))}
        #{after_dial(after_dial)}
      } elsif ($line =~ /^\\{"op":"audio"/) {
        $line =~ s/^\\{"op":"audio"/{"event":"audio"/;
        print $line;
      } elsif ($line =~ /^\\{"op":"key","id":"([^"]*)"/) {
        print '{"event":"key_sent","id":"' . $1 . '"}' . "\\n";
      } elsif ($line =~ /^\\{"op":"hangup"/) {
        #{on_hangup(Keyword.get(opts, :on_hangup, {[@ended_local], 0}))}
      }
    }
    open(my $eof, '>', q{#{ctx.eof}}) or die;
    close($eof);
    #{on_eof(ctx, Keyword.get(opts, :on_eof, :exit))}
    """

    path = Path.join(ctx.tmp_dir, "fermix-sip")
    File.write!(path, script)
    File.chmod!(path, 0o755)
    path
  end

  # Each line as hex, so no text a test hands the fake needs Perl quoting.
  defp say(lines) do
    Enum.map_join(lines, "\n", fn line ->
      ~s|print pack("H*", "#{Base.encode16(line)}") . "\\n";|
    end)
  end

  # Bounded: a fake whose test gave up exits on its own within 10 s.
  defp wait_for(go) do
    ~s|my $tries = 0; until (-e q{#{go}} or $tries++ > 1000) { select(undef, undef, undef, 0.01); }|
  end

  defp after_hello(opts),
    do: if(Keyword.get(opts, :exit_after_hello, false), do: "exit 0;", else: "")

  defp after_dial(:read), do: ""
  defp after_dial({:exit, code}), do: "exit #{code};"
  defp after_dial(stopped) when stopped in [:close_stdin, :stop_reading], do: "sleep 30; exit 0;"

  defp on_hangup({:keep_reading, lines}), do: say(lines)
  defp on_hangup({lines, code}), do: say(lines) <> "\nexit #{code};"

  defp on_eof(_ctx, :linger), do: "sleep 30; exit 0;"

  defp on_eof(ctx, :exit) do
    ~s|select(undef, undef, undef, 0.2); open(my $done, '>', q{#{ctx.hung_up}}) or die; | <>
      ~s|close($done); exit 0;|
  end

  defp start_leg(ctx, fake_opts \\ [], leg_opts \\ []) do
    opts =
      Keyword.merge(
        [
          owner: self(),
          binary_path: fake(ctx, fake_opts),
          os_type: {:unix, :linux},
          hello_timeout_ms: @never_ms,
          exit_grace_ms: @never_ms,
          stop_grace_ms: @never_ms
        ],
        leg_opts
      )

    start_supervised!({PhoneLeg, opts})
  end

  defp dial do
    %Dial{
      server: %{host: "sip.example.net", port: 5061},
      stun: %{host: "stun.example.net", port: 3478},
      destination: "+12125550123",
      caller_number: "+14155550142",
      username: "invented-connection",
      password: @password,
      max_call_ms: 600_000
    }
  end

  # The ops the fake read, in order.
  defp ops(ctx) do
    case File.read(ctx.log) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!(&1)["op"])
      {:error, :enoent} -> []
    end
  end

  defp os_pid(leg), do: :sys.get_state(leg).os_pid

  # The fake says `line` after `hello`; the leg ends it, having placed no call.
  defp assert_breaks_protocol(ctx, line, reason) do
    leg = start_leg(ctx, after_hello: [line], on_eof: :linger)
    os_pid = os_pid(leg)

    assert_receive {:phone_leg, ^leg, {:down, {:crashed, {:protocol_error, ^reason}}}},
                   @helper_ms

    await_dead(os_pid)
  end

  # A monitor the leg has taken in, before another process ends it.
  defp monitor!(pid) do
    ref = Process.monitor(pid)
    {:monitored_by, watchers} = Process.info(pid, :monitored_by)
    assert self() in watchers
    ref
  end

  defp await_file(path, attempts \\ div(@helper_ms, @poll_ms)) do
    cond do
      File.exists?(path) ->
        :ok

      attempts == 0 ->
        flunk("#{Path.basename(path)} never appeared")

      true ->
        # sleep: polls a file the fake writes, which tells no process
        Process.sleep(@poll_ms)
        await_file(path, attempts - 1)
    end
  end

  # `kill -0` answers whether the pid still names a process.
  defp await_dead(os_pid, attempts \\ div(@helper_ms, @poll_ms)) do
    {_out, status} = System.cmd("kill", ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true)

    cond do
      status != 0 ->
        :ok

      attempts == 0 ->
        flunk("the fake helper #{os_pid} is still running")

      true ->
        # sleep: polls an OS process, which tells no process
        Process.sleep(@poll_ms)
        await_dead(os_pid, attempts - 1)
    end
  end

  describe "a call" do
    test "answered: audio both ways, a key, a hang-up, then the leg goes down", ctx do
      heard = ~s({"event":"audio","pcmu":"#{@heard}"})
      leg = start_leg(ctx, on_dial: [@trying, @ringing, @answered, heard])
      ref = Process.monitor(leg)
      os_pid = os_pid(leg)

      assert :ok = PhoneLeg.dial(leg, dial())
      assert_receive {:phone_leg, ^leg, {:dialed, ^os_pid}}, @helper_ms
      assert is_integer(os_pid)
      assert_receive {:phone_leg, ^leg, {:trying, "invented-call-id-1"}}, @helper_ms
      assert_receive {:phone_leg, ^leg, :ringing}, @helper_ms
      assert_receive {:phone_leg, ^leg, :answered}, @helper_ms
      assert_receive {:phone_leg, ^leg, {:audio, @heard}}, @helper_ms

      # The fake echoes the frame it was handed as the frame it hears.
      assert :ok = PhoneLeg.play(leg, @played)
      assert_receive {:phone_leg, ^leg, {:audio, @played}}, @helper_ms
      assert :ok = PhoneLeg.clear(leg)
      assert :ok = PhoneLeg.press(leg, "k1", "5")
      assert_receive {:phone_leg, ^leg, {:key_sent, "k1"}}, @helper_ms

      assert :ok = PhoneLeg.hangup(leg)

      assert_receive {:phone_leg, ^leg,
                      {:ended, %{by: :local, acknowledged: true, duration_ms: 1200}}},
                     @helper_ms

      assert_receive {:phone_leg, ^leg, {:down, :finished}}, @helper_ms
      assert_receive {:DOWN, ^ref, :process, ^leg, :normal}, @helper_ms

      assert ops(ctx) == ["dial", "audio", "clear", "key", "hangup"]
      [dialed | _rest] = ctx.log |> File.read!() |> String.split("\n")

      assert %{"destination" => "+12125550123", "password" => @password, "max_call_ms" => 600_000} =
               Jason.decode!(dialed)
    end

    test "rings, then fails: the carrier's words reach the owner", ctx do
      rejected =
        ~s({"event":"failed","sent":true,"status":486,"reason":"rejected","detail":"Busy Here"})

      leg = start_leg(ctx, on_dial: [@trying, @ringing, rejected], after_dial: {:exit, 0})

      assert :ok = PhoneLeg.dial(leg, dial())
      assert_receive {:phone_leg, ^leg, {:trying, _call_id}}, @helper_ms
      assert_receive {:phone_leg, ^leg, :ringing}, @helper_ms

      assert_receive {:phone_leg, ^leg,
                      {:failed,
                       %{sent: true, status: 486, reason: :rejected, detail: "Busy Here"}}},
                     @helper_ms

      assert_receive {:phone_leg, ^leg, {:down, :finished}}, @helper_ms
    end

    test "a dial before hello is held, and a hang-up behind it, until hello", ctx do
      leg = start_leg(ctx, wait_for_go: true)

      assert :ok = PhoneLeg.dial(leg, dial())
      assert :ok = PhoneLeg.hangup(leg)
      assert %{phase: :starting, dial: %Dial{}, hangup_held?: true} = :sys.get_state(leg)
      assert ops(ctx) == []
      # Held, the dial is not written: the leg says so only once it is.
      refute_received {:phone_leg, ^leg, {:dialed, _os_pid}}

      File.write!(ctx.go, "")
      assert_receive {:phone_leg, ^leg, {:dialed, _os_pid}}, @helper_ms
      assert_receive {:phone_leg, ^leg, {:trying, _call_id}}, @helper_ms
      assert_receive {:phone_leg, ^leg, {:ended, %{by: :local}}}, @helper_ms
      assert_receive {:phone_leg, ^leg, {:down, :finished}}, @helper_ms
      assert ops(ctx) == ["dial", "hangup"]
    end

    test "a second dial is refused, and so is a hang-up before any dial", ctx do
      leg = start_leg(ctx)

      assert {:error, :not_dialed} = PhoneLeg.hangup(leg)
      assert :ok = PhoneLeg.dial(leg, dial())
      assert {:error, :already_dialed} = PhoneLeg.dial(leg, dial())
      assert_receive {:phone_leg, ^leg, :answered}, @helper_ms
      assert {:error, :already_dialed} = PhoneLeg.dial(leg, dial())
    end

    test "a value the protocol refuses is refused before the leg hears of it", ctx do
      leg = start_leg(ctx)

      assert {:error, {:invalid, :destination}} =
               PhoneLeg.dial(leg, %{dial() | destination: "2125550123"})

      assert {:error, {:invalid, :pcmu}} = PhoneLeg.play(leg, "not a frame")
      assert {:error, {:invalid, :key}} = PhoneLeg.press(leg, "k1", "E")
      assert %{dial: :none} = :sys.get_state(leg)
    end

    test "keys and audio before the call is answered are refused or dropped, never sent", ctx do
      leg = start_leg(ctx, on_dial: [@trying, @ringing], on_hangup: {[@withdrawn], 0})

      log =
        capture_log(fn ->
          assert :ok = PhoneLeg.dial(leg, dial())
          assert_receive {:phone_leg, ^leg, :ringing}, @helper_ms

          assert {:error, :not_answered} = PhoneLeg.press(leg, "k1", "5")
          assert :ok = PhoneLeg.play(leg, @played)
          assert :ok = PhoneLeg.play(leg, @played)
          assert :ok = PhoneLeg.clear(leg)
          assert :ok = PhoneLeg.hangup(leg)

          assert_receive {:phone_leg, ^leg, {:ended, %{duration_ms: 0}}}, @helper_ms
          assert_receive {:phone_leg, ^leg, {:down, :finished}}, @helper_ms
        end)

      # The fake exited on the hang-up, so it read every op written before it.
      assert ops(ctx) == ["dial", "hangup"]
      assert length(String.split(log, "dropped audio played before the call was answered")) == 2
    end

    test "nothing is sent once the helper has ended the call", ctx do
      leg = start_leg(ctx, on_dial: [@trying, @answered, @ended_remote])

      assert :ok = PhoneLeg.dial(leg, dial())
      assert_receive {:phone_leg, ^leg, {:ended, %{by: :remote}}}, @helper_ms

      assert :ok = PhoneLeg.play(leg, @played)
      assert :ok = PhoneLeg.clear(leg)
      assert {:error, :ended} = PhoneLeg.press(leg, "k1", "5")
      assert :ok = PhoneLeg.hangup(leg)

      # Shut down, the leg closes the port: the fake reads to the end of its
      # stdin, so its log holds everything the leg wrote.
      :ok = stop_supervised!(PhoneLeg)
      assert_receive {:phone_leg, ^leg, {:down, {:crashed, :stopped}}}
      await_file(ctx.eof)
      assert ops(ctx) == ["dial"]
    end
  end

  describe "the helper's end" do
    test "an error event, then exit 1, is the helper's error in its own words", ctx do
      error =
        ~s({"event":"error","code":"internal","message":"the media socket\\u0007 could not be bound"})

      leg = start_leg(ctx, on_dial: [error], after_dial: {:exit, 1})

      assert :ok = PhoneLeg.dial(leg, dial())

      assert_receive {:phone_leg, ^leg,
                      {:down, {:helper_error, :internal, "the media socket  could not be bound"}}},
                     @helper_ms
    end

    # The protocol's last event: the helper says it, ends its call and exits 1,
    # so the leg takes nothing after it.
    test "anything after an error breaks the protocol", ctx do
      error = ~s({"event":"error","code":"internal","message":"the media socket failed"})
      leg = start_leg(ctx, on_dial: [@trying, error, @ended_local], after_dial: {:exit, 1})

      assert :ok = PhoneLeg.dial(leg, dial())
      assert_receive {:phone_leg, ^leg, {:trying, _call_id}}, @helper_ms

      assert_receive {:phone_leg, ^leg,
                      {:down, {:crashed, {:protocol_error, {:unexpected, :ended, :trying}}}}},
                     @helper_ms

      refute_received {:phone_leg, ^leg, {:ended, _fields}}
    end

    # End of stdin before a dial makes a helper exit 0 with no event; one that
    # does so on its own has still been asked for nothing.
    test "an exit 0 before any dial was written placed no call, and is no crash", ctx do
      leg = start_leg(ctx, exit_after_hello: true)

      assert_receive {:phone_leg, ^leg, {:down, :not_dialed}}, @helper_ms
      refute_received {:phone_leg, ^leg, {:dialed, _os_pid}}
    end

    test "an ended before answered that lasted breaks the protocol", ctx do
      leg = start_leg(ctx, on_dial: [@trying, @ringing, @ended_local])
      os_pid = os_pid(leg)

      assert :ok = PhoneLeg.dial(leg, dial())
      assert_receive {:phone_leg, ^leg, :ringing}, @helper_ms

      assert_receive {:phone_leg, ^leg,
                      {:down,
                       {:crashed, {:protocol_error, {:invalid_field, :ended, :duration_ms}}}}},
                     @helper_ms

      refute_received {:phone_leg, ^leg, {:ended, _fields}}
      await_dead(os_pid)
    end

    test "any other exit status is a crash", ctx do
      leg = start_leg(ctx, on_dial: [@trying], after_dial: {:exit, 3})

      assert :ok = PhoneLeg.dial(leg, dial())
      assert_receive {:phone_leg, ^leg, {:trying, _call_id}}, @helper_ms
      assert_receive {:phone_leg, ^leg, {:down, {:crashed, {:exited, 3}}}}, @helper_ms
    end

    test "an exit 0 with no failed or ended before it is a crash", ctx do
      leg = start_leg(ctx, on_dial: [@trying, @answered], after_dial: {:exit, 0})

      assert :ok = PhoneLeg.dial(leg, dial())
      assert_receive {:phone_leg, ^leg, :answered}, @helper_ms
      assert_receive {:phone_leg, ^leg, {:down, {:crashed, {:exited, 0}}}}, @helper_ms
    end

    test "no hello in time ends the helper", ctx do
      leg = start_leg(ctx, hello: nil, on_eof: :linger)
      %{os_pid: os_pid, timers: %{hello: timer}} = :sys.get_state(leg)

      # The wait runs out 10 s after the spawn, long after the helper runs.
      await_file(ctx.seen)
      send(leg, {:timeout, timer, :hello})
      assert_receive {:phone_leg, ^leg, {:down, {:crashed, :no_hello}}}, @helper_ms
      await_dead(os_pid)
    end

    test "a helper speaking another protocol version is ended, its dial never written", ctx do
      hello = ~s({"event":"hello","protocol_version":2,"helper_version":"9.0.0"})
      leg = start_leg(ctx, hello: hello, wait_for_go: true, on_eof: :linger)
      os_pid = os_pid(leg)

      assert :ok = PhoneLeg.dial(leg, dial())
      File.write!(ctx.go, "")
      assert_receive {:phone_leg, ^leg, {:down, {:crashed, {:protocol_version, 2}}}}, @helper_ms
      refute_received {:phone_leg, ^leg, {:trying, _call_id}}
      await_dead(os_pid)
      assert ops(ctx) == []
    end

    test "an over-long line ends the helper", ctx do
      assert_breaks_protocol(ctx, String.duplicate("x", 70_000), :line_too_long)
    end

    test "a line that is not JSON ends the helper", ctx do
      assert_breaks_protocol(ctx, "not json", :not_json)
    end

    test "an unknown event ends the helper", ctx do
      assert_breaks_protocol(ctx, ~s({"event":"surprise"}), :unknown_event)
    end

    test "an event out of order ends the helper", ctx do
      assert_breaks_protocol(ctx, @answered, {:unexpected, :answered, :ready})
    end

    test "a helper that does not exit after its last event is ended", ctx do
      leg = start_leg(ctx, on_dial: [@trying, @answered, @ended_remote], on_eof: :linger)
      os_pid = os_pid(leg)

      assert :ok = PhoneLeg.dial(leg, dial())
      assert_receive {:phone_leg, ^leg, {:ended, %{by: :remote}}}, @helper_ms

      send(leg, {:timeout, :sys.get_state(leg).timers.exit, :exit})
      assert_receive {:phone_leg, ^leg, {:down, {:crashed, :no_exit}}}, @helper_ms
      await_dead(os_pid)
    end

    # The fake closes its stdin before it says `answered`, and the leg writes
    # audio only after reading it, so the write always meets a closed pipe.
    test "a helper whose pipe closed under the leg's write is a crash, and its group killed",
         ctx do
      leg = start_leg(ctx, after_dial: :close_stdin)
      os_pid = os_pid(leg)

      assert :ok = PhoneLeg.dial(leg, dial())
      assert_receive {:phone_leg, ^leg, :answered}, @helper_ms
      assert :ok = PhoneLeg.play(leg, @played)
      assert_receive {:phone_leg, ^leg, {:down, {:crashed, {:port_closed, :epipe}}}}, @helper_ms
      await_dead(os_pid)
    end

    # The fake stops reading after `answered`; once the pipe and the port's
    # queue are full, a write would suspend the leg. It is refused instead.
    # About 1.9 MB of frames: more than a pipe and the port's queue hold.
    test "a helper that stops reading is ended, and never blocks the leg", ctx do
      leg = start_leg(ctx, after_dial: :stop_reading)
      os_pid = os_pid(leg)

      assert :ok = PhoneLeg.dial(leg, dial())
      assert_receive {:phone_leg, ^leg, :answered}, @helper_ms
      for _frame <- 1..8_000, do: :ok = PhoneLeg.play(leg, @played)

      assert_receive {:phone_leg, ^leg, {:down, {:crashed, :not_reading}}}, @helper_ms
      await_dead(os_pid)
    end
  end

  describe "stop/1" do
    test "a helper that obeys hangs up and exits, and stop returns once it is gone", ctx do
      leg = start_leg(ctx)

      assert :ok = PhoneLeg.dial(leg, dial())
      assert_receive {:phone_leg, ^leg, :answered}, @helper_ms

      # The grace is an hour: only the helper's exit can end the wait.
      assert :ok = PhoneLeg.stop(leg)
      assert_received {:phone_leg, ^leg, {:ended, %{by: :local}}}
      assert_received {:phone_leg, ^leg, {:down, :finished}}
      assert ops(ctx) == ["dial", "hangup"]
    end

    test "a helper that ignores the hang-up is killed after the grace", ctx do
      ignored = {:keep_reading, [~s({"event":"audio","pcmu":"#{@marker}"})]}
      leg = start_leg(ctx, on_hangup: ignored, on_eof: :linger)
      os_pid = os_pid(leg)

      assert :ok = PhoneLeg.dial(leg, dial())
      assert_receive {:phone_leg, ^leg, :answered}, @helper_ms

      stopping = Task.async(fn -> PhoneLeg.stop(leg) end)
      # The fake answers the hang-up it ignores with a frame of its own, so the
      # leg has written it, and armed the grace, once the frame is here.
      assert_receive {:phone_leg, ^leg, {:audio, @marker}}, @helper_ms
      send(leg, {:timeout, :sys.get_state(leg).timers.stop, :stop})

      assert :ok = Task.await(stopping, @helper_ms)
      assert_receive {:phone_leg, ^leg, {:down, {:crashed, :killed}}}
      await_dead(os_pid)
    end

    test "a helper whose port has closed ends the stop at once", ctx do
      leg = start_leg(ctx, after_dial: :close_stdin)

      assert :ok = PhoneLeg.dial(leg, dial())
      assert_receive {:phone_leg, ^leg, :answered}, @helper_ms

      # The hang-up meets the closed pipe; the port's EXIT ends the wait, not
      # the hour-long grace. A leg already gone answers at once too.
      assert :ok = PhoneLeg.stop(leg)
      assert_received {:phone_leg, ^leg, {:down, {:crashed, {:port_closed, :epipe}}}}
      assert :ok = PhoneLeg.stop(leg)
    end

    test "a helper that placed no call is ended at once", ctx do
      leg = start_leg(ctx, on_eof: :linger)
      os_pid = os_pid(leg)

      assert :ok = PhoneLeg.stop(leg)
      assert_received {:phone_leg, ^leg, {:down, {:crashed, :stopped}}}
      await_dead(os_pid)
    end
  end

  describe "containment" do
    test "an owner killed outright leaves the helper its end of stdin, and time to hang up",
         ctx do
      binary = fake(ctx)
      test = self()

      opts = [binary_path: binary, os_type: {:unix, :linux}, hello_timeout_ms: @never_ms]

      owner =
        spawn(fn ->
          {:ok, leg} = PhoneLeg.start_link([owner: self()] ++ opts)
          send(test, {:leg, leg})

          receive do
            :never -> :ok
          end
        end)

      on_exit(fn -> Process.exit(owner, :kill) end)
      assert_receive {:leg, leg}, @helper_ms
      ref = monitor!(leg)

      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^ref, :process, ^leg, _reason}, @helper_ms
      await_file(ctx.hung_up)
    end

    test "an owner that is not the starter is watched all the same", ctx do
      owner =
        spawn(fn ->
          receive do
            :never -> :ok
          end
        end)

      on_exit(fn -> Process.exit(owner, :kill) end)
      leg = start_leg(ctx, [], owner: owner)
      ref = monitor!(leg)

      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^ref, :process, ^leg, :normal}, @helper_ms
      await_file(ctx.hung_up)
    end

    test "the helper starts with no arguments and none of the daemon's environment", ctx do
      leg = start_leg(ctx)

      assert :ok = PhoneLeg.dial(leg, dial())
      assert_receive {:phone_leg, ^leg, {:trying, _call_id}}, @helper_ms
      assert File.read!(ctx.seen) == "\n0"
    end
  end

  describe "starting" do
    test "a helper that is not there, or cannot be run, starts nothing", ctx do
      absent = Path.join(ctx.tmp_dir, "absent")
      assert {:error, :helper_missing} = PhoneLeg.start_link(owner: self(), binary_path: absent)
      refute PhoneLeg.available?(binary_path: absent)

      binary = fake(ctx)
      File.chmod!(binary, 0o644)

      assert {:error, {:spawn_failed, :eacces}} =
               PhoneLeg.start_link(owner: self(), binary_path: binary, os_type: {:unix, :linux})

      refute File.exists?(ctx.seen)
    end

    test "macOS without the disclaim shim starts nothing", ctx do
      binary = fake(ctx)
      darwin = [binary_path: binary, os_type: {:unix, :darwin}]

      assert {:error, {:disclaim_shim_missing, _message}} =
               PhoneLeg.start_link([owner: self(), shim_path: nil] ++ darwin)

      refute PhoneLeg.available?([shim_path: nil] ++ darwin)
      assert PhoneLeg.available?([shim_path: "/invented/disclaim"] ++ darwin)
      assert PhoneLeg.available?(binary_path: binary, os_type: {:unix, :linux})
      refute File.exists?(ctx.seen)
    end

    test "macOS spawns through the disclaim shim and refuses without one" do
      assert {:ok, {"/shim", ["/bin/fermix-sip"]}} =
               PhoneLeg.spawn_plan("/bin/fermix-sip", {:unix, :darwin}, "/shim")

      assert {:error, {:disclaim_shim_missing, message}} =
               PhoneLeg.spawn_plan("/bin/fermix-sip", {:unix, :darwin}, nil)

      assert message ==
               "macOS disclaim shim is not built — rebuild fermix (mix compile) or reinstall"

      assert {:ok, {"/bin/fermix-sip", []}} =
               PhoneLeg.spawn_plan("/bin/fermix-sip", {:unix, :linux}, nil)

      assert {:ok, {"/bin/fermix-sip", []}} =
               PhoneLeg.spawn_plan("/bin/fermix-sip", {:unix, :linux}, "/shim")
    end

    test "a release carries the helper in fermix_core's priv" do
      assert PhoneLeg.default_binary_path() ==
               Application.app_dir(:fermix_core, "priv/sip_helper/bin/fermix-sip")
    end
  end

  describe "secrets" do
    test "the password reaches the helper and nothing else", ctx do
      log_line = ~s({"event":"log","level":"warn","message":"the carrier\\u0007 sent a refresh"})
      heard = ~s({"event":"audio","pcmu":"#{@heard}"})
      leg = start_leg(ctx, wait_for_go: true, on_dial: [@trying, log_line, @answered, heard])

      log =
        capture_log(fn ->
          assert :ok = PhoneLeg.dial(leg, dial())

          # Held until hello: the state holds the dial, and prints without it.
          held = :sys.get_state(leg)
          assert %Dial{password: @password} = held.dial
          refute inspect(held) =~ @password
          refute inspect(:sys.get_status(leg)) =~ @password

          File.write!(ctx.go, "")
          assert_receive {:phone_leg, ^leg, {:audio, @heard}}, @helper_ms
          assert %{dial: :done} = :sys.get_state(leg)
          assert :ok = PhoneLeg.hangup(leg)
          assert_receive {:phone_leg, ^leg, {:down, :finished}}, @helper_ms
        end)

      {:messages, messages} = Process.info(self(), :messages)
      assert {:phone_leg, leg, {:trying, "invented-call-id-1"}} in messages
      assert {:phone_leg, leg, :answered} in messages
      refute inspect(messages) =~ @password

      assert log =~ "fermix-sip: the carrier  sent a refresh"
      refute log =~ @password
      assert ctx.log |> File.read!() |> String.contains?(@password)
    end

    test "a status or crash report prints no password, audio or key" do
      {:ok, play} = Protocol.audio(@played)
      {:ok, press} = Protocol.key("k1", "5")
      [port | _others] = Port.list()

      state = %{dial: dial(), acc: ~s({"event":"audio","pcmu":"#{@heard}), timers: %{}}

      for message <- [
            {:dial, dial()},
            {:"$gen_cast", {:play, play}},
            {:press, press},
            {port, {:data, {:eol, ~s({"event":"audio","pcmu":"#{@heard}"})}}}
          ] do
        printed =
          inspect(
            PhoneLeg.format_status(%{
              state: state,
              message: message,
              reason: {%RuntimeError{message: @password}, [{PhoneLeg, :dial, [dial()], []}]}
            })
          )

        refute printed =~ @password
        refute printed =~ @played
        refute printed =~ @heard
        refute printed =~ ~s("key":"5")
      end
    end
  end
end
