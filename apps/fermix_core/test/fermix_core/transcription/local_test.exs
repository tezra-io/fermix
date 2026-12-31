defmodule FermixCore.Transcription.LocalTest do
  # async: false — every test repoints FERMIX_HOME and the plugins and
  # transcription app env.
  use ExUnit.Case, async: false

  alias FermixCore.Transcription.Local
  alias FermixCore.Transcription.Local.Packs
  alias FermixCore.Transcription.Local.SidecarInstaller
  alias FermixCore.Transcription.Segment
  alias FermixCore.Transcription.StreamSession
  alias FermixTestSupport.FakeStt

  @model "a recognizer's bytes\n"
  @vad "a voice detector's bytes\n"

  # The stand-in is a script, which only an unconfined spawn can run.
  @unconfined [os: {:unix, :linux}]

  setup do
    prev_home = System.get_env("FERMIX_HOME")
    prev_plugins = Application.get_env(:fermix_core, :plugins)
    prev_transcription = Application.get_env(:fermix_core, :transcription)

    home = FermixTestSupport.SafeRm.make_tmp_dir!("fermix-stt-local")
    System.put_env("FERMIX_HOME", home)
    Application.delete_env(:fermix_core, :plugins)
    Application.put_env(:fermix_core, :transcription, [])

    on_exit(fn ->
      case prev_home do
        nil -> System.delete_env("FERMIX_HOME")
        value -> System.put_env("FERMIX_HOME", value)
      end

      restore(:plugins, prev_plugins)
      restore(:transcription, prev_transcription)
      FermixTestSupport.SafeRm.rm_rf(home)
    end)

    FermixTestSupport.NamedAgent.start!(:stt_local_requests, fn -> [] end)
    %{home: home}
  end

  defp restore(key, nil), do: Application.delete_env(:fermix_core, key)
  defp restore(key, value), do: Application.put_env(:fermix_core, key, value)

  def serve(%Plug.Conn{} = conn) do
    Agent.update(:stt_local_requests, &[conn.request_path | &1])

    case Path.basename(conn.request_path) do
      "fermix-stt" -> Plug.Conn.send_resp(conn, 200, File.read!(FakeStt.binary()))
      "fr-de.tzf.gz" -> Plug.Conn.send_resp(conn, 200, :zlib.gzip(@model))
      "silero_vad.onnx.gz" -> Plug.Conn.send_resp(conn, 200, :zlib.gzip(@vad))
      _other -> Plug.Conn.send_resp(conn, 404, "no such file")
    end
  end

  describe "backend metadata" do
    test "declares itself streaming, on-device, live, and able to wait" do
      assert Local.name() == :local

      assert Local.capabilities() == %{
               streaming?: true,
               local?: true,
               live?: true,
               waits?: true
             }
    end
  end

  describe "language/1" do
    test "is English for a home that never chose one" do
      assert Local.language() == "en"
    end

    test "is the Speech language setting, or the one a caller names" do
      Application.put_env(:fermix_core, :transcription, speech_language: "uk")
      assert Local.language() == "uk"
      assert Local.language(language: "fr") == "fr"
    end
  end

  describe "available?/1" do
    test "a machine this build pins a sidecar for can run the backend before any install" do
      assert Local.available?(pinned())
    end

    test "a machine with no pinned sidecar cannot" do
      refute Local.available?(releases: %{})
    end

    test "a sidecar already present is available whatever the pins say", %{home: home} do
      install_sidecar(home)

      assert Local.available?(releases: %{})
    end
  end

  # On-device speech is offered wherever the machine can run it.
  describe "offer/2" do
    test "is offered on a machine with a build" do
      assert Local.offer("openai", pinned()) == :offer
      assert Local.offer("local", pinned()) == :offer
    end

    test "is left out on a machine with no build, with the sentence a door answers" do
      assert Local.offer("openai", releases: %{}) ==
               {:hidden, SidecarInstaller.error_message(:no_release_pinned)}
    end

    test "is shown and refused where a configuration names it on a machine with no build" do
      assert Local.offer("local", releases: %{}) ==
               {:shown, SidecarInstaller.error_message(:no_release_pinned)}
    end
  end

  describe "configured?/1" do
    test "reports a missing sidecar distinctly from a missing pack", %{home: home} do
      assert Local.configured?(pinned()) == {:error, :sidecar_not_installed}

      install_sidecar(home)
      assert Local.configured?(pinned()) == {:error, :pack_not_installed}

      install_pack("en-ru-uk")
      assert Local.configured?(pinned()) == :ok
    end

    # No install fixes a machine the build has no sidecar for, so it is not
    # reported as one that is merely not installed yet.
    test "a machine with no pinned sidecar reports that, not a missing install" do
      assert Local.configured?(releases: %{}) == {:error, :no_release_pinned}
    end

    test "the installed pack is the Speech language's, and only that one counts", %{home: home} do
      install_sidecar(home)
      install_pack("en-ru-uk")

      Application.put_env(:fermix_core, :transcription, speech_language: "ru")
      assert Local.configured?([]) == :ok

      Application.put_env(:fermix_core, :transcription, speech_language: "fr")
      assert Local.configured?([]) == {:error, :pack_not_installed}
    end

    test "a language no pack has is named", %{home: home} do
      install_sidecar(home)

      assert Local.configured?(language: "tlh") == {:error, {:unknown_language, "tlh"}}
    end
  end

  describe "transcribe/2" do
    test "fails loud with the missing half named, and never falls back to a hosted backend" do
      assert Local.transcribe("/tmp/note.ogg", pinned()) == {:error, :sidecar_not_installed}
    end

    test "fails loud on a machine with no pinned sidecar" do
      assert Local.transcribe("/tmp/note.ogg", releases: %{}) == {:error, :no_release_pinned}
    end

    test "an unconfigured call still emits an errored provider span" do
      attach_spans()

      assert Local.transcribe("/tmp/note.ogg", pinned()) == {:error, :sidecar_not_installed}

      assert_receive {:span, _measurements, metadata}
      assert metadata.provider == :local
      assert metadata.model == "tinyasr/en-ru-uk"
      assert metadata.status == :error
      assert metadata.error_code == "provider_error"
    end

    test "runs through the sidecar in the Speech language", %{home: home} do
      install_sidecar(home)
      install_pack("en-ru-uk", mode: "echo")
      Application.put_env(:fermix_core, :transcription, speech_language: "uk")
      note = Path.join(home, "note.ogg")
      File.write!(note, "an ogg's bytes")
      attach_spans()

      assert {:ok, text} = Local.transcribe(note, [{:batch_timeout_ms, 2_000} | @unconfined])
      assert text =~ "language=uk bytes=14 received=14 frames=1 env=0 args=--pack "
      assert text =~ "/models/stt/tinyasr/#{Packs.revision()}/en-ru-uk"

      assert_receive {:span, measurements, metadata}
      assert metadata.provider == :local
      assert metadata.model == "tinyasr/en-ru-uk"
      assert metadata.purpose == :transcription
      assert metadata.status == :ok
      assert is_integer(measurements.duration_ms)
    end
  end

  describe "open_stream/2 and open_live/2" do
    test "refuse before starting a process when nothing is installed" do
      assert Local.open_stream(self(), pinned()) == {:error, :sidecar_not_installed}
      assert Local.open_live(self(), pinned()) == {:error, :sidecar_not_installed}
    end

    test "refuse before starting a process on a machine with no pinned sidecar" do
      assert Local.open_stream(self(), releases: %{}) == {:error, :no_release_pinned}
    end

    test "open a stream on the installed pack, live only when asked", %{home: home} do
      install_sidecar(home)
      install_pack("en-ru-uk", mode: "echo")

      {:ok, stream} = Local.open_stream(self(), @unconfined)
      StreamSession.finish(stream)
      assert_receive {:transcript_segment, ^stream, %Segment{text: text}}, 2_000
      assert text =~ "language=en live=false pcm=0 "

      {:ok, live} = Local.open_live(self(), @unconfined)
      StreamSession.finish(live)
      assert_receive {:transcript_segment, ^live, %Segment{text: text}}, 2_000
      assert text =~ "language=en live=true pcm=0 "
    end
  end

  describe "starts/1" do
    test "starts the sidecar on the installed pack, and lets it go", %{home: home} do
      install_sidecar(home)
      install_pack("en-ru-uk")

      assert Local.starts(@unconfined) == :ok
    end

    test "says why speech does not start", %{home: home} do
      install_sidecar(home)
      install_pack("en-ru-uk", mode: "error")

      assert {:error, {:sidecar_error, "decode_failed", _message}} = Local.starts(@unconfined)
    end

    test "says what is missing before it starts anything" do
      assert Local.starts(pinned()) == {:error, :sidecar_not_installed}
    end
  end

  describe "live_settings/1" do
    test "is the same while the sidecar, the pack and the language are", %{home: home} do
      install_sidecar(home)
      install_pack("en-ru-uk")

      assert {:ok, english} = Local.live_settings([])
      assert Local.live_settings([]) == {:ok, english}
      assert {:ok, russian} = Local.live_settings(language: "ru")
      refute russian == english
    end

    test "is an error while the backend cannot run" do
      assert Local.live_settings(pinned()) == {:error, :sidecar_not_installed}
    end
  end

  describe "ensure_installed/1" do
    test "refuses loud while the sidecar has no pinned release" do
      assert Local.ensure_installed(releases: %{}) == {:error, :no_release_pinned}
    end

    test "installs the sidecar and the Speech language's pack, telling bytes of the whole",
         %{home: home} do
      Application.put_env(:fermix_core, :transcription, speech_language: "de")
      test_pid = self()
      seams = seams()
      total = File.stat!(FakeStt.binary()).size + Packs.download_bytes("fr-de", seams)

      assert Local.ensure_installed([{:progress, &send(test_pid, {:progress, &1})} | seams]) ==
               :ok

      assert Packs.installed?("fr-de")
      assert SidecarInstaller.installed?()
      assert_received {:progress, {:bytes, 0, ^total}}
      assert {:bytes, ^total, ^total} = last_progress()
      assert File.ls!(Path.join([home, "plugins", "stt"])) == [SidecarInstaller.version()]
    end

    test "removes every other pack and the Parakeet model once the new one is in", %{home: home} do
      install_sidecar(home)
      english = install_pack("en-ru-uk")
      parakeet = Path.join([home, "models", "stt", "sherpa-onnx", "parakeet-tdt-0.6b-v3-int8"])
      File.mkdir_p!(parakeet)

      assert Local.ensure_installed([{:language, "fr"} | seams()]) == :ok

      assert Packs.installed?("fr-de")
      refute File.exists?(english)
      refute File.exists?(Path.dirname(parakeet))
    end

    test "a failed download changes nothing and keeps the pack in use", %{home: home} do
      install_sidecar(home)
      english = install_pack("en-ru-uk")

      assert {:error, {:download_status, 404, _url}} =
               Local.ensure_installed([{:language, "ja"} | seams()])

      assert File.exists?(english)
      refute Packs.installed?("ja")
    end

    test "is a no-op, with no request and no progress, once everything is present",
         %{home: home} do
      install_sidecar(home)
      install_pack("en-ru-uk")
      test_pid = self()

      assert Local.ensure_installed([{:progress, &send(test_pid, {:progress, &1})} | seams()]) ==
               :ok

      assert Agent.get(:stt_local_requests, & &1) == []
      refute_received {:progress, _event}
    end
  end

  defp install_sidecar(home) do
    path = Path.join([home, "dev-plugins", "stt_sidecar", "bin", target(), "fermix-stt"])
    File.mkdir_p!(Path.dirname(path))
    File.ln_s!(FakeStt.binary(), path)
    Application.put_env(:fermix_core, :plugins, dev_local: Path.join(home, "dev-plugins"))
    path
  end

  # `mode` is the stand-in's: what it answers with (`FakeStt`).
  defp install_pack(pack, opts \\ []) do
    dir = Packs.dir(pack)
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "model.tzf"), @model)
    File.write!(Path.join(dir, "silero_vad.onnx"), @vad)
    File.write!(Path.join(dir, "mode"), Keyword.get(opts, :mode, "ok"))
    dir
  end

  defp seams do
    sidecar = File.read!(FakeStt.binary())

    [
      releases: %{
        target() => %{
          url: "https://stt.test/fermix-stt",
          sha256: sha256(sidecar),
          bytes: byte_size(sidecar)
        }
      },
      catalog: %{
        "en-ru-uk.tzf.gz" => pinned_gzip(@model),
        "fr-de.tzf.gz" => pinned_gzip(@model),
        "ja.tzf.gz" => pinned_gzip(@model),
        "silero_vad.onnx.gz" => pinned_gzip(@vad)
      },
      req_options: [plug: &__MODULE__.serve/1]
    ]
  end

  defp pinned_gzip(bytes) do
    gzip = :zlib.gzip(bytes)
    {sha256(gzip), byte_size(gzip)}
  end

  defp sha256(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

  defp last_progress(last \\ nil) do
    receive do
      {:progress, event} -> last_progress(event)
    after
      0 -> last
    end
  end

  defp target do
    {:ok, target} = SidecarInstaller.target()
    target
  end

  # A machine this build pins a sidecar for, whichever one the suite runs on.
  defp pinned, do: [releases: FermixTestSupport.SttPins.for_this_host()]

  defp attach_spans do
    handler = "stt-local-#{System.unique_integer([:positive])}"
    test_pid = self()

    :telemetry.attach(
      handler,
      [:fermix, :provider, :call],
      fn _event, measurements, metadata, _config ->
        send(test_pid, {:span, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end
end
