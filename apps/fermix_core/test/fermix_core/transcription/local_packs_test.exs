defmodule FermixCore.Transcription.Local.PacksTest do
  # async: false — every test repoints FERMIX_HOME, which is global.
  use ExUnit.Case, async: false

  alias FermixCore.Transcription.Local.Packs

  @model "a recognizer's bytes\n"
  @vad "a voice detector's bytes\n"

  setup do
    prev_home = System.get_env("FERMIX_HOME")
    home = FermixTestSupport.SafeRm.make_tmp_dir!("fermix-stt-packs")
    System.put_env("FERMIX_HOME", home)

    on_exit(fn ->
      case prev_home do
        nil -> System.delete_env("FERMIX_HOME")
        value -> System.put_env("FERMIX_HOME", value)
      end

      FermixTestSupport.SafeRm.rm_rf(home)
    end)

    FermixTestSupport.NamedAgent.start!(:stt_packs_requests, fn -> [] end)
    %{home: home, tree: Path.join([home, "models", "stt", "tinyasr", Packs.revision()])}
  end

  # A plug that serves each gzip by its name in the repository and records
  # every request, so an install of a present pack can be proven to make none.
  def serve(%Plug.Conn{} = conn) do
    Agent.update(:stt_packs_requests, &[conn.request_path | &1])

    case Path.basename(conn.request_path) do
      "en-ru-uk.tzf.gz" -> Plug.Conn.send_resp(conn, 200, :zlib.gzip(@model))
      "silero_vad.onnx.gz" -> Plug.Conn.send_resp(conn, 200, :zlib.gzip(@vad))
      _other -> Plug.Conn.send_resp(conn, 404, "no such file")
    end
  end

  describe "the languages" do
    test "every language is recognized by a pack whose files are pinned" do
      languages = Packs.languages()

      assert length(languages) == 81
      assert languages == Enum.uniq_by(languages, &elem(&1, 0))
      assert Enum.map(languages, &elem(&1, 1)) == Enum.sort(Enum.map(languages, &elem(&1, 1)))

      packs =
        for {code, _label} <- languages, uniq: true do
          {:ok, pack} = Packs.pack(code)
          assert Packs.download_bytes(pack) > 30_000_000
          pack
        end

      assert length(packs) == 37
    end

    test "English is the default, recognized by the en-ru-uk pack" do
      assert Packs.default_language() == "en"
      assert Packs.pack("en") == {:ok, "en-ru-uk"}
      assert Packs.label("en") == {:ok, "English"}
    end

    test "the English download is the pack's gzip and the detector's, as pinned" do
      assert Packs.download_bytes("en-ru-uk") == 33_400_935 + 1_936_861
    end

    test "a language no pack has is refused by its code" do
      assert Packs.pack("tlh") == {:error, {:unknown_language, "tlh"}}
      assert Packs.label("tlh") == {:error, {:unknown_language, "tlh"}}
    end
  end

  describe "install/2" do
    test "downloads, checks and unzips the pack, then moves it into place whole", ctx do
      assert Packs.install("en-ru-uk", seams()) == :ok

      dir = Path.join(ctx.tree, "en-ru-uk")
      assert Packs.dir("en-ru-uk") == dir
      assert File.ls!(dir) |> Enum.sort() == ["model.tzf", "silero_vad.onnx"]
      assert File.read!(Path.join(dir, "model.tzf")) == @model
      assert File.read!(Path.join(dir, "silero_vad.onnx")) == @vad
      assert Packs.installed?("en-ru-uk")
      assert staging(ctx.home) == []
    end

    test "tells every byte it downloads, and they add up to the whole" do
      test_pid = self()
      progress = &send(test_pid, {:bytes, &1})

      assert Packs.install("en-ru-uk", Keyword.put(seams(), :progress, progress)) == :ok
      assert Enum.sum(received()) == Packs.download_bytes("en-ru-uk", seams())
    end

    test "a checksum that does not match installs nothing", ctx do
      wrong = String.duplicate("0", 64)
      catalog = Map.update!(catalog(), "en-ru-uk.tzf.gz", fn {_sha, bytes} -> {wrong, bytes} end)

      assert {:error, {:checksum_mismatch, "en-ru-uk.tzf.gz", ^wrong, _actual}} =
               Packs.install("en-ru-uk", Keyword.put(seams(), :catalog, catalog))

      refute Packs.installed?("en-ru-uk")
      refute File.exists?(Path.join(ctx.tree, "en-ru-uk"))
      assert staging(ctx.home) == []
    end

    test "a size that does not match installs nothing", ctx do
      catalog =
        Map.update!(catalog(), "silero_vad.onnx.gz", fn {sha, bytes} -> {sha, bytes + 1} end)

      assert {:error, {:size_mismatch, "silero_vad.onnx.gz", _pinned, _got}} =
               Packs.install("en-ru-uk", Keyword.put(seams(), :catalog, catalog))

      refute Packs.installed?("en-ru-uk")
      assert staging(ctx.home) == []
    end

    test "a download the server refuses installs nothing", ctx do
      catalog = Map.put(catalog(), "fr-de.tzf.gz", {String.duplicate("0", 64), 10})

      assert {:error, {:download_status, 404, url}} =
               Packs.install("fr-de", Keyword.put(seams(), :catalog, catalog))

      assert url =~ "/resolve/#{Packs.revision()}/models/fr-de.tzf.gz"
      refute Packs.installed?("fr-de")
      assert staging(ctx.home) == []
    end

    test "a pack that is not pinned is refused before any request" do
      assert Packs.install("tlh", seams()) == {:error, {:unknown_pack, "tlh"}}
      assert Agent.get(:stt_packs_requests, & &1) == []
    end

    test "an installed pack makes no requests" do
      assert Packs.install("en-ru-uk", seams()) == :ok
      requested = Agent.get(:stt_packs_requests, & &1)
      assert length(requested) == 2

      assert Packs.install("en-ru-uk", seams()) == :ok
      assert Agent.get(:stt_packs_requests, & &1) == requested
    end
  end

  describe "prune/1" do
    test "keeps the pack in use and removes every other, other revisions and Parakeet", ctx do
      stt = Path.join([ctx.home, "models", "stt"])
      keep = Path.join(ctx.tree, "fr-de")
      other = Path.join(ctx.tree, "en-ru-uk")

      old_revision =
        Path.join([stt, "tinyasr", "0000000000000000000000000000000000000000", "fr-de"])

      parakeet = Path.join([stt, "sherpa-onnx", "parakeet-tdt-0.6b-v3-int8"])
      Enum.each([keep, other, old_revision, parakeet], &File.mkdir_p!/1)
      File.write!(Path.join(keep, "model.tzf"), @model)

      assert Packs.prune("fr-de") == :ok

      assert File.read!(Path.join(keep, "model.tzf")) == @model
      assert File.ls!(ctx.tree) == ["fr-de"]
      assert File.ls!(Path.join(stt, "tinyasr")) == [Packs.revision()]
      refute File.exists?(Path.join(stt, "sherpa-onnx"))
    end

    # An engine that stopped mid-download left its staging folder behind; an
    # install still running in this engine (the setup page's, beside the app's)
    # keeps its own.
    test "removes what an earlier engine's install left behind, and only that", ctx do
      stt = Path.join([ctx.home, "models", "stt"])
      keep = Path.join(ctx.tree, "fr-de")
      left = Path.join(stt, ".staging-1-7")
      running = Path.join(stt, ".staging-#{System.pid()}-9")
      Enum.each([keep, left, running], &File.mkdir_p!/1)
      File.write!(Path.join(left, "fr-de.tzf.gz"), "half a download")

      assert Packs.prune("fr-de") == :ok

      refute File.exists?(left)
      assert File.dir?(running)
      assert File.dir?(keep)
    end

    test "on a home with no packs is nothing to do" do
      assert Packs.prune("en-ru-uk") == :ok
    end
  end

  defp seams, do: [catalog: catalog(), req_options: [plug: &__MODULE__.serve/1]]

  defp catalog do
    %{
      "en-ru-uk.tzf.gz" => pinned(@model),
      "silero_vad.onnx.gz" => pinned(@vad)
    }
  end

  defp pinned(bytes) do
    gzip = :zlib.gzip(bytes)
    {:sha256 |> :crypto.hash(gzip) |> Base.encode16(case: :lower), byte_size(gzip)}
  end

  defp received do
    receive do
      {:bytes, bytes} -> [bytes | received()]
    after
      0 -> []
    end
  end

  defp staging(home) do
    case File.ls(Path.join([home, "models", "stt"])) do
      {:ok, names} -> Enum.filter(names, &String.starts_with?(&1, ".staging-"))
      {:error, :enoent} -> []
    end
  end
end
