defmodule FermixCore.Transcription.Local.SidecarTest do
  # async: true — every case drives its own Port against the stand-in sidecar,
  # in a pack folder of its own, and touches no global state.
  use ExUnit.Case, async: true

  alias FermixCore.Sandbox.PathPolicy
  alias FermixCore.Transcription.Local.Sidecar
  alias FermixTestSupport.FakeStt

  @fixtures Path.expand("../../../priv/stt/fixtures", __DIR__)

  # Short deadlines so the hang cases fail fast; production callers pass none of
  # these and get the FermixCore.Timeouts values.
  @fast [hello_timeout_ms: 500, batch_timeout_ms: 500]

  # The bound for a spawned process's report and death; a loaded runner can
  # take seconds to spawn one.
  @arrival_ms 10_000

  # The stand-in is a perl script, which no Seatbelt profile for one binary can
  # run, so it is started as on Linux; the macOS spawn is proven below with
  # system binaries under the real profile.
  @unconfined {:unix, :linux}

  describe "codec" do
    test "decodes every protocol fixture" do
      assert {:ok, %{"event" => "hello", "protocol_version" => 2, "engine" => "tinyasr"}} =
               decode_fixture("hello.json")

      assert {:ok, %{"event" => "result", "id" => "b1", "text" => text}} =
               decode_fixture("result.json")

      assert text =~ "quick brown fox"

      assert {:ok,
              %{"event" => "segment", "t0_ms" => 280, "t1_ms" => 1200, "final" => false} = seg} =
               decode_fixture("segment.json")

      assert seg["join"] == false

      assert {:ok, %{"event" => "stream_done", "segments" => 2}} =
               decode_fixture("stream_done.json")

      assert {:ok, %{"event" => "error", "code" => "decode_failed"}} =
               decode_fixture("error.json")

      assert {:ok, %{"event" => "stream_started", "id" => "s1"}} =
               decode_fixture("stream_started.json")

      assert {:ok, %{"event" => "pong", "id" => "s1"}} = decode_fixture("pong.json")
    end

    test "the golden hello matches the version this build speaks" do
      {:ok, hello} = decode_fixture("hello.json")
      assert hello["protocol_version"] == Sidecar.protocol_version()
    end

    test "encode emits one newline-terminated JSON object" do
      line = IO.iodata_to_binary(Sidecar.encode(%{"op" => "shutdown"}))

      assert String.ends_with?(line, "\n")
      assert {:ok, %{"op" => "shutdown"}} = Sidecar.decode_line(String.trim_trailing(line, "\n"))
    end

    test "undecodable and non-object lines are reported, never guessed at" do
      assert {:error, {:malformed, "not json"}} = Sidecar.decode_line("not json")
      assert {:error, {:malformed, "[1,2,3]"}} = Sidecar.decode_line("[1,2,3]")
    end

    test "chunk_pcm splits at the audio frame cap and keeps sample alignment" do
      cap = Sidecar.audio_chunk_bytes()
      pcm = :binary.copy(<<1, 0>>, div(cap, 2) + 7)

      chunks = Sidecar.chunk_pcm(pcm)

      assert [^cap, 14] = Enum.map(chunks, &byte_size/1)
      assert IO.iodata_to_binary(chunks) == pcm
      assert Enum.all?(chunks, &(rem(byte_size(&1), 2) == 0))
    end

    test "chunk_pcm leaves a chunk at or under the cap alone" do
      pcm = :binary.copy(<<0, 1>>, 10)
      assert Sidecar.chunk_pcm(pcm) == [pcm]
    end
  end

  describe "line reassembly" do
    test "a noeol run accumulates until the terminator arrives" do
      state = %{port: nil, acc: "", session_id: nil}
      line = ~s({"event":"result","id":"b1","text":"hello there","duration_ms":1})
      {head, tail} = String.split_at(line, 20)

      assert {:partial, state} = Sidecar.handle_data(state, {:noeol, head})
      assert state.acc == head
      assert {:line, frame, state} = Sidecar.handle_data(state, {:eol, tail})
      assert frame["text"] == "hello there"
      assert state.acc == ""
    end

    test "a line past the cap is a protocol error, not more buffering" do
      state = %{port: nil, acc: "", session_id: nil}
      oversize = :binary.copy("x", 8_388_608 + 1)

      assert {:error, {:protocol_error, {:line_too_long, _bytes}}, state} =
               Sidecar.handle_data(state, {:noeol, oversize})

      assert state.acc == ""
    end

    test "a malformed whole line is a protocol error and clears the accumulator" do
      state = %{port: nil, acc: "", session_id: nil}

      assert {:error, {:protocol_error, {:malformed, "{oops"}}, state} =
               Sidecar.handle_data(state, {:eol, "{oops"})

      assert state.acc == ""
    end
  end

  describe "spawn_plan/4" do
    test "macOS starts it through the disclaim shim, under its Seatbelt profile" do
      assert {:ok, {"/priv/disclaim", args}} =
               Sidecar.spawn_plan(
                 "/stt/fermix-stt",
                 "/packs/en",
                 {:unix, :darwin},
                 "/priv/disclaim"
               )

      assert ["/usr/bin/sandbox-exec", "-p", profile | rest] = args

      assert rest == [
               "-D",
               "BINARY=/stt/fermix-stt",
               "-D",
               "PACK=/packs/en",
               "/stt/fermix-stt",
               "--pack",
               "/packs/en"
             ]

      assert profile == Sidecar.profile()
    end

    test "macOS without the disclaim shim refuses instead of starting it bare" do
      assert Sidecar.spawn_plan("/stt/fermix-stt", "/packs/en", {:unix, :darwin}, nil) ==
               {:error,
                {:disclaim_shim_missing,
                 "macOS disclaim shim is not built — rebuild fermix (mix compile) or reinstall"}}
    end

    test "Linux starts it directly: the sidecar locks itself" do
      assert Sidecar.spawn_plan("/stt/fermix-stt", "/packs/en", {:unix, :linux}, nil) ==
               {:ok, {"/stt/fermix-stt", ["--pack", "/packs/en"]}}
    end

    test "the profile denies by default and names its paths only as parameters" do
      profile = Sidecar.profile()

      assert profile =~ "(deny default)"
      assert profile =~ ~s|(allow process-exec (literal (param "BINARY")))|
      assert profile =~ ~s|(subpath (param "PACK"))|
      refute profile =~ "network"
      refute profile =~ "file-write"
    end
  end

  if match?({:unix, :darwin}, :os.type()) do
    # Each refusal is seen to happen: system binaries stand in for the sidecar
    # under the real profile, started by the sidecar's own spawn.
    describe "the macOS lock" do
      setup do
        pack = FakeStt.pack!()
        outside = FermixTestSupport.SafeRm.make_tmp_dir!("fake-stt-outside")
        File.write!(Path.join(pack, "inside.txt"), "inside\n")
        File.write!(Path.join(outside, "outside.txt"), "outside\n")

        on_exit(fn ->
          FakeStt.remove!(pack)
          FermixTestSupport.SafeRm.rm_rf!(outside)
        end)

        {:ok, pack} = PathPolicy.resolve_links(pack)
        {:ok, outside} = PathPolicy.resolve_links(outside)
        %{pack: pack, outside: outside}
      end

      test "it reads its pack", %{pack: pack} do
        assert {["inside"], 0} = run("/bin/cat", [Path.join(pack, "inside.txt")], pack)
      end

      test "it reads no file outside its pack", %{pack: pack, outside: outside} do
        assert {_said, status} = run("/bin/cat", [Path.join(outside, "outside.txt")], pack)
        assert status != 0
      end

      test "it reaches no network", %{pack: pack} do
        {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
        on_exit(fn -> :gen_tcp.close(listener) end)
        {:ok, port} = :inet.port(listener)

        assert {_said, status} = run("/usr/bin/nc", ["-z", "127.0.0.1", "#{port}"], pack)
        assert status != 0
        assert :gen_tcp.accept(listener, 0) == {:error, :timeout}
      end

      test "it starts no other program", %{pack: pack} do
        assert {said, status} = run("/usr/bin/env", ["/bin/echo", "started"], pack)
        assert status != 0
        refute "started" in said
      end
    end

    defp run(binary, args, pack) do
      shim = Application.app_dir(:fermix_nif, "priv/disclaim")
      {:ok, plan} = Sidecar.confine(binary, args, pack, {:unix, :darwin}, shim)
      {:ok, state} = Sidecar.spawn(plan, [])
      collect(state.port, [])
    end

    defp collect(port, lines) do
      receive do
        {^port, {:data, {:eol, line}}} -> collect(port, [line | lines])
        {^port, {:data, {:noeol, line}}} -> collect(port, [line | lines])
        {^port, {:exit_status, status}} -> {Enum.reverse(lines), status}
      after
        @arrival_ms -> flunk("the confined program did not exit")
      end
    end
  end

  describe "handshake" do
    test "opens against the stand-in and closes cleanly" do
      pack = pack!()
      assert {:ok, state} = Sidecar.open(open_opts(pack))
      assert is_port(state.port)
      assert Sidecar.close(state) == :ok
    end

    test "refuses a protocol-version mismatch" do
      pack = pack!(proto: 1)

      assert {:error, {:protocol_mismatch, %{fermix: 2, sidecar: 1}}} =
               Sidecar.open(open_opts(pack))
    end

    test "a missing binary fails loud without spawning anything" do
      pack = pack!()

      assert Sidecar.open(binary_path: "/no/such/fermix-stt", pack: pack, os: @unconfined) ==
               {:error, {:sidecar_missing, "/no/such/fermix-stt"}}
    end

    test "a silent sidecar trips the hello deadline with the Timeouts shape" do
      pack = pack!(mode: "hang_hello")

      assert {:error, {:timeout, :stt_sidecar_hello, 300}} =
               Sidecar.open(open_opts(pack, hello_timeout_ms: 300))
    end

    # Rule 4 (own resources on every path): a sidecar wedged in compute is not
    # reading stdin, so the shutdown op and the port's EOF are never observed —
    # close must SIGKILL its process group after the grace, or every timeout
    # teardown orphans a fermix-stt with the pack resident. ERTS makes each
    # spawn_executable child its own group leader, so kill(-os_pid) is exactly
    # the sidecar (and :esrch — already exited — is silent success).
    test "close kills a sidecar that ignores shutdown instead of orphaning it" do
      pack = pack!(mode: "hang")
      assert {:ok, state} = Sidecar.open(open_opts(pack))
      assert is_integer(state.os_pid) and state.os_pid > 0

      # Wedge it: `hang` sleeps 10s once the recording is in, reading nothing.
      :ok = Sidecar.send_op(state, %{"op" => "transcribe", "id" => "w1", "bytes" => 1})
      :ok = Sidecar.send_op(state, %{"op" => "recording", "id" => "w1", "data" => "AA=="})

      assert Sidecar.close(state) == :ok

      # Dead well before the 10s sleep could end on its own, so the exit came
      # from close's kill and not from the sidecar finishing on its own.
      assert eventually_dead(state.os_pid, 3_000)
    end

    # A sidecar whose input is closed fails the `shutdown` write with EPIPE,
    # and the port exits with that reason and no exit status. To an owner that
    # traps exits, that EXIT ends close's wait as an exit status does, and the
    # group is still killed: a closed input does not prove the sidecar gone.
    # The stand-in closes its input before its hello and stays up 60s, so only
    # the closed pipe can end the wait, and the grace is an hour.
    test "close of a sidecar whose input is closed kills it at once" do
      test_pid = self()
      pack = pack!(mode: "deaf")

      spawn_link(fn ->
        Process.flag(:trap_exit, true)
        {:ok, state} = Sidecar.open(open_opts(pack, shutdown_grace_ms: 3_600_000))
        send(test_pid, {:sidecar, state.os_pid})
        send(test_pid, {:closed, Sidecar.close(state)})
      end)

      assert_receive {:sidecar, os_pid}, @arrival_ms
      assert_receive {:closed, :ok}, @arrival_ms
      assert eventually_dead(os_pid, @arrival_ms)
    end
  end

  # Whether no process runs with `pack` in its arguments, the stand-in's
  # `--pack <dir>`, a folder of this test's own; `pgrep` signals nothing.
  defp eventually_gone(pack, budget_ms) do
    deadline = System.monotonic_time(:millisecond) + budget_ms
    poll_gone(pack, deadline)
  end

  defp poll_gone(pack, deadline) do
    {_out, status} = System.cmd("pgrep", ["-f", "--pack " <> pack], stderr_to_stdout: true)

    cond do
      status != 0 -> true
      System.monotonic_time(:millisecond) >= deadline -> false
      true -> Process.sleep(25) && poll_gone(pack, deadline)
    end
  end

  defp eventually_dead(os_pid, budget_ms) do
    deadline = System.monotonic_time(:millisecond) + budget_ms
    poll_dead(os_pid, deadline)
  end

  # The probe must OBSERVE liveness, never cause it: probing with
  # kill_pgid(_, :sigkill) would kill the very group it is asking about, so the
  # assertion held whether or not close/1 killed anything and the gate could
  # not fail. `kill -0` is the non-destructive check this suite already uses in
  # command_host_test.exs.
  defp poll_dead(os_pid, deadline) do
    cond do
      not alive?(os_pid) -> true
      System.monotonic_time(:millisecond) >= deadline -> false
      true -> Process.sleep(25) && poll_dead(os_pid, deadline)
    end
  end

  defp alive?(os_pid) do
    {_out, status} =
      System.cmd("kill", ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true)

    status == 0
  end

  describe "batch/2" do
    setup do
      dir = FermixTestSupport.SafeRm.make_tmp_dir!("stt-recordings")
      on_exit(fn -> FermixTestSupport.SafeRm.rm_rf!(dir) end)
      note = Path.join(dir, "note.ogg")
      File.write!(note, :binary.copy(<<7>>, 1_000))
      %{dir: dir, note: note}
    end

    test "returns the sidecar's transcript", %{note: note} do
      assert Sidecar.batch(note, batch_opts(pack!())) ==
               {:ok, "The quick brown fox jumps over the lazy dog."}
    end

    test "sends the language, the size and the recording itself in frames of 64 KiB",
         %{dir: dir} do
      note = Path.join(dir, "long.ogg")
      File.write!(note, :binary.copy(<<1, 2, 3>>, 50_000))

      assert {:ok, text} = Sidecar.batch(note, batch_opts(pack!(mode: "echo"), language: "uk"))
      assert text =~ "language=uk bytes=150000 received=150000 frames=3 "
    end

    test "starts it with an empty environment and nothing but its pack", %{note: note} do
      pack = pack!(mode: "echo")
      {:ok, resolved} = PathPolicy.resolve_links(pack)

      assert {:ok, text} = Sidecar.batch(note, batch_opts(pack))
      assert text =~ ~r/ env=0 args=--pack #{Regex.escape(resolved)}\z/
    end

    test "reassembles a transcript far longer than the port's line window", %{note: note} do
      assert {:ok, text} = Sidecar.batch(note, batch_opts(pack!(mode: "long")))

      assert byte_size(text) > 65_536
      assert String.starts_with?(text, "fake ")
    end

    test "surfaces an error frame with its code and message", %{note: note} do
      assert Sidecar.batch(note, batch_opts(pack!(mode: "error"))) ==
               {:error, {:sidecar_error, "decode_failed", "unsupported container: audio/amr"}}
    end

    test "a sidecar that dies mid-request reports its exit status", %{note: note} do
      assert Sidecar.batch(note, batch_opts(pack!(mode: "die"))) == {:error, {:sidecar_exit, 3}}
    end

    # The stand-in exits on the first frame while the rest are still going out,
    # so the port can end with :epipe and no exit status. This test process
    # traps nothing, as the gateway's does not: it gets an error tuple.
    test "a sidecar that dies while the recording is still going out is an error",
         %{dir: dir} do
      note = Path.join(dir, "long.ogg")
      File.write!(note, :binary.copy(<<1, 2, 3>>, 700_000))

      assert {:error, {:sidecar_exit, _why}} = Sidecar.batch(note, batch_opts(pack!(mode: "die")))
    end

    # The stand-in closes its input before its hello and stays up: the write
    # meets a closed pipe, and the sidecar is killed, not left running.
    test "a sidecar that closed its input is an error, and is killed", %{note: note} do
      pack = pack!(mode: "deaf")
      {:ok, resolved} = PathPolicy.resolve_links(pack)

      assert {:error, {:sidecar_exit, _why}} = Sidecar.batch(note, batch_opts(pack))
      assert eventually_gone(resolved, @arrival_ms)
    end

    test "a sidecar that never answers trips the batch deadline", %{note: note} do
      assert {:error, {:timeout, :stt_sidecar_batch, 500}} =
               Sidecar.batch(note, batch_opts(pack!(mode: "hang")))
    end

    test "an empty recording refuses before spawning", %{dir: dir} do
      empty = Path.join(dir, "empty.ogg")
      File.write!(empty, "")

      assert Sidecar.batch(empty, batch_opts("/no/such/pack")) == {:error, :empty_recording}
    end

    test "a recording past 100 MiB refuses before spawning", %{dir: dir} do
      big = Path.join(dir, "big.ogg")
      {:ok, file} = File.open(big, [:write, :raw, :binary])
      :ok = :file.pwrite(file, 104_857_600, <<0>>)
      :ok = File.close(file)

      assert Sidecar.batch(big, batch_opts("/no/such/pack")) ==
               {:error, {:recording_too_large, 104_857_601, 104_857_600}}
    end

    test "a recording that cannot be read refuses before spawning", %{dir: dir} do
      assert Sidecar.batch(Path.join(dir, "missing.ogg"), batch_opts("/no/such/pack")) ==
               {:error, {:recording_unreadable, :enoent}}
    end
  end

  defp pack!(opts \\ []) do
    pack = FakeStt.pack!(opts)
    on_exit(fn -> FakeStt.remove!(pack) end)
    pack
  end

  defp open_opts(pack, extra \\ []) do
    Keyword.merge([binary_path: FakeStt.binary(), pack: pack, os: @unconfined], extra)
  end

  defp batch_opts(pack, extra \\ []) do
    @fast |> Keyword.merge(open_opts(pack, language: "en")) |> Keyword.merge(extra)
  end

  defp decode_fixture(name) do
    @fixtures
    |> Path.join(name)
    |> File.read!()
    |> String.trim_trailing("\n")
    |> Sidecar.decode_line()
  end
end
