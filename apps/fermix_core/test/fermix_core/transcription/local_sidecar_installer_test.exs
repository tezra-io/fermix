defmodule FermixCore.Transcription.Local.SidecarInstallerTest do
  # async: false — every test repoints FERMIX_HOME and the plugins app env.
  use ExUnit.Case, async: false

  alias FermixCore.Transcription.Local.SidecarInstaller

  @artifact "fermix-stt-fake-binary\n"
  @artifact_sha256 :sha256 |> :crypto.hash(@artifact) |> Base.encode16(case: :lower)

  setup do
    prev_home = System.get_env("FERMIX_HOME")
    prev_plugins = Application.get_env(:fermix_core, :plugins)

    home = FermixTestSupport.SafeRm.make_tmp_dir!("fermix-stt-installer")
    System.put_env("FERMIX_HOME", home)
    Application.delete_env(:fermix_core, :plugins)

    on_exit(fn ->
      case prev_home do
        nil -> System.delete_env("FERMIX_HOME")
        value -> System.put_env("FERMIX_HOME", value)
      end

      case prev_plugins do
        nil -> Application.delete_env(:fermix_core, :plugins)
        value -> Application.put_env(:fermix_core, :plugins, value)
      end

      FermixTestSupport.SafeRm.rm_rf(home)
    end)

    {:ok, target} = SidecarInstaller.target()
    %{home: home, target: target}
  end

  def artifact_plug(%Plug.Conn{} = conn), do: Plug.Conn.send_resp(conn, 200, @artifact)

  test "plugin_name is the stable card identifier" do
    assert SidecarInstaller.plugin_name() == "stt_sidecar"
  end

  test "target resolves to a supported artifact string on this host", %{target: target} do
    assert target in ~w(macos-aarch64 macos-x86_64 linux-x86_64 linux-aarch64)
  end

  # The pins are the v0.2.0 release's own bare binaries, one per target it
  # builds; it builds no macos-x86_64.
  test "the shipped build pins protocol 2's sidecar for each target its release builds" do
    assert SidecarInstaller.version() == "0.2.0"
    releases = SidecarInstaller.releases()
    assert releases |> Map.keys() |> Enum.sort() == ~w(linux-aarch64 linux-x86_64 macos-aarch64)

    for {target, %{url: url, sha256: sha256, bytes: bytes}} <- releases do
      assert url ==
               "https://github.com/tezra-io/fermix-stt/releases/download/v0.2.0/fermix-stt-" <>
                 target

      assert sha256 =~ ~r/\A[0-9a-f]{64}\z/
      assert is_integer(bytes) and bytes > 0
    end
  end

  describe "install/1 with no pinned release" do
    test "refuses rather than downloading something unpinned" do
      # Inject an empty table so this exercises the refusal on any host, including
      # macos-aarch64 where the shipped `install/0` would really download.
      assert SidecarInstaller.install(releases: %{}) == {:error, :no_release_pinned}
    end

    test "a releases table without an entry for this host refuses the same way" do
      assert SidecarInstaller.install(
               releases: %{"solaris-sparc" => pin("http://x/y", @artifact_sha256)}
             ) == {:error, :no_release_pinned}
    end

    # The sentence reaches operators on every surface that refuses on-device
    # speech, so it names what they can do and never the sidecar-author loop.
    test "carries the operator copy doctor and setup render verbatim" do
      assert SidecarInstaller.error_message(:no_release_pinned) ==
               "On-device speech isn't available on this machine. " <>
                 "Choose another transcription backend."

      refute SidecarInstaller.error_message(:no_release_pinned) =~ "dev_local"
    end
  end

  describe "release_pinned?/1" do
    test "answers from the injected table, the same seam install/1 takes" do
      refute SidecarInstaller.release_pinned?(releases: %{})
      assert SidecarInstaller.release_pinned?(releases: FermixTestSupport.SttPins.for_this_host())
    end

    test "a table pinning only other targets does not pin this one" do
      refute SidecarInstaller.release_pinned?(
               releases: %{"solaris-sparc" => pin("http://x/y", @artifact_sha256)}
             )
    end
  end

  describe "install/1 with a pinned release" do
    test "downloads, verifies, and installs executable under its version", %{
      home: home,
      target: target
    } do
      assert {:ok, path} =
               SidecarInstaller.install(
                 releases: releases(target, @artifact_sha256),
                 req_options: [plug: &__MODULE__.artifact_plug/1]
               )

      assert path == Path.join([home, "plugins", "stt", "0.2.0", target, "fermix-stt"])
      assert File.read!(path) == @artifact
      assert {:ok, %File.Stat{mode: mode}} = File.stat(path)
      assert Bitwise.band(mode, 0o111) != 0
      assert SidecarInstaller.installed?()
      assert SidecarInstaller.binary_path() == {:ok, path}
    end

    test "tells every byte it downloads, and knows the whole before the first", %{
      target: target
    } do
      test_pid = self()
      releases = releases(target, @artifact_sha256)

      assert SidecarInstaller.download_bytes(releases: releases) == byte_size(@artifact)

      assert {:ok, _path} =
               SidecarInstaller.install(
                 releases: releases,
                 req_options: [plug: &__MODULE__.artifact_plug/1],
                 progress: &send(test_pid, {:bytes, &1})
               )

      assert_received {:bytes, bytes}
      assert bytes == byte_size(@artifact)
      assert SidecarInstaller.download_bytes(releases: releases) == 0
    end

    # An installed sidecar of another version would fail every call on the
    # protocol check, and the unversioned v0.1.1 install would keep its bytes.
    test "removes every other version once this one is in place", %{
      home: home,
      target: target
    } do
      stt = Path.join([home, "plugins", "stt"])
      old = Path.join([stt, "bin", target, "fermix-stt"])
      older = Path.join([stt, "0.1.9", target, "fermix-stt"])
      Enum.each([old, older], &write_binary!/1)

      assert {:ok, path} =
               SidecarInstaller.install(
                 releases: releases(target, @artifact_sha256),
                 req_options: [plug: &__MODULE__.artifact_plug/1]
               )

      assert File.ls!(stt) == ["0.2.0"]
      assert File.regular?(path)
    end

    test "a checksum mismatch installs nothing and leaves no partial file", %{
      home: home,
      target: target
    } do
      wrong = String.duplicate("0", 64)

      assert {:error, {:checksum_mismatch, ^wrong, actual}} =
               SidecarInstaller.install(
                 releases: releases(target, wrong),
                 req_options: [plug: &__MODULE__.artifact_plug/1]
               )

      assert actual == @artifact_sha256
      assert File.ls!(Path.join([home, "plugins", "stt", "0.2.0", target])) == []
      refute SidecarInstaller.installed?()
    end
  end

  describe "resolution without downloading" do
    test "not installed with neither a dev_local build nor a downloaded binary" do
      refute SidecarInstaller.installed?()
      assert SidecarInstaller.binary_path() == {:error, :not_installed}
    end

    test "a dev_local build wins and satisfies installed?", %{home: home, target: target} do
      binary = dev_local_binary(home, target, 0o755)

      assert SidecarInstaller.binary_path() == {:ok, binary}
      assert SidecarInstaller.installed?()
    end

    test "a dev_local build without the exec bit is not installed", %{
      home: home,
      target: target
    } do
      dev_local_binary(home, target, 0o644)

      refute SidecarInstaller.installed?()
    end

    test "a dev_local root with no built binary resolves nothing", %{home: home} do
      Application.put_env(:fermix_core, :plugins, dev_local: Path.join(home, "dev-plugins"))

      assert SidecarInstaller.binary_path() == {:error, :not_installed}
    end
  end

  defp releases(target, sha256), do: %{target => pin("http://stt.test/fermix-stt", sha256)}

  defp pin(url, sha256), do: %{url: url, sha256: sha256, bytes: byte_size(@artifact)}

  defp write_binary!(path) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "#!/bin/sh\n")
    File.chmod!(path, 0o755)
  end

  defp dev_local_binary(home, target, mode) do
    path = Path.join([home, "dev-plugins", "stt_sidecar", "bin", target, "fermix-stt"])

    Application.put_env(:fermix_core, :plugins, dev_local: Path.join(home, "dev-plugins"))
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "#!/bin/sh\n")
    File.chmod!(path, mode)
    path
  end
end
