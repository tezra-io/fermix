defmodule FermixCore.ComputerUse.SidecarInstallerTest do
  use ExUnit.Case, async: false

  # compux only ships a sidecar artifact for macos-aarch64 and linux-x86_64.
  # On any other host (e.g. the linux-aarch64 CI leg, or an unsupported OS like
  # Windows) Compux.Binary.target/0 returns an error — {:unsupported_target,..},
  # {:unsupported_os,..}, or {:unsupported_arch,..}; skip the module with an
  # explicit reason instead of crashing the setup's `{:ok, target} =` match.
  case Compux.Binary.target() do
    {:ok, _target} ->
      :ok

    {:error, reason} ->
      @moduletag skip:
                   "compux ships no sidecar artifact for this host: " <>
                     "#{inspect(reason)} (supported: macos-aarch64, linux-x86_64)"
  end

  alias FermixCore.ComputerUse.SidecarInstaller

  # What arrives returns at once, so the bound costs a passing test nothing.
  @arrival_ms 10_000

  setup do
    prev_home = System.get_env("FERMIX_HOME")
    prev_plugins = Application.get_env(:fermix_core, :plugins)

    home =
      Path.join([
        System.tmp_dir!(),
        "fermix-cu-installer",
        "home-#{System.unique_integer([:positive])}"
      ])

    File.mkdir_p!(home)
    System.put_env("FERMIX_HOME", home)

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

    {:ok, target} = Compux.Binary.target()
    %{home: home, target: target, version: to_string(Application.spec(:compux, :vsn))}
  end

  defp write_bin(path, mode) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "#!/bin/sh\n")
    File.chmod!(path, mode)
    path
  end

  # A fermix `[fermix_core.plugins] dev_local` checkout of the sidecar.
  defp dev_local_binary(home, target, mode) do
    Application.put_env(:fermix_core, :plugins, dev_local: Path.join(home, "dev-plugins"))

    write_bin(
      Path.join([home, "dev-plugins", "computer_use_sidecar", "bin", target, "compux"]),
      mode
    )
  end

  # The compux download cache under FERMIX_HOME/plugins/compux/<vsn>/<target>/, where
  # the executable is inside `Fermix Computer Use.app` on macOS and a bare `compux`
  # elsewhere (mirrors Compux.Binary.exec_relpath/1).
  defp cache_binary(home, version, target, mode) do
    root = Path.join([home, "plugins", "compux", version, target])
    write_bin(Path.join(root, cache_exec_relpath(target)), mode)
  end

  defp cache_exec_relpath("macos-" <> _), do: "Fermix Computer Use.app/Contents/MacOS/compux"
  defp cache_exec_relpath(_target), do: "compux"

  defp version_dir(home, version), do: Path.join([home, "plugins", "compux", version])

  test "plugin_name is the stable card identifier" do
    assert SidecarInstaller.plugin_name() == "computer_use_sidecar"
  end

  test "installed? is false with neither a dev_local build nor a cached binary" do
    refute SidecarInstaller.installed?()
  end

  describe "dev_local build (the plugin-author loop)" do
    test "binary_path + installed? resolve a 0755 dev_local build", %{home: home, target: target} do
      binary = dev_local_binary(home, target, 0o755)
      assert {:ok, ^binary} = SidecarInstaller.binary_path()
      assert SidecarInstaller.installed?()
    end

    test "installed? is false when the dev_local binary is not executable", %{
      home: home,
      target: target
    } do
      dev_local_binary(home, target, 0o644)
      refute SidecarInstaller.installed?()
    end
  end

  describe "compux download cache" do
    test "installed? + binary_path resolve a cached 0755 binary", %{
      home: home,
      target: target,
      version: version
    } do
      binary = cache_binary(home, version, target, 0o755)
      assert SidecarInstaller.installed?()
      assert {:ok, ^binary} = SidecarInstaller.binary_path()
    end

    test "installed? on an empty cache stays false WITHOUT downloading", %{home: _home} do
      # The readiness hot path must never trigger a network fetch. With no cached
      # binary and no dev_local build, installed? is a pure false.
      refute SidecarInstaller.installed?()
    end

    # macOS resolves the helper's bundle id to any copy still on disk, so a
    # version an upgrade left behind could keep its old name in System Settings.
    test "install keeps this version's helper and removes every other version", %{
      home: home,
      target: target,
      version: version
    } do
      binary = cache_binary(home, version, target, 0o755)
      cache_binary(home, "0.13.0", target, 0o755)

      assert {:ok, ^binary} = SidecarInstaller.install()
      assert File.regular?(binary)
      refute File.exists?(version_dir(home, "0.13.0"))
    end

    test "an older version that cannot be removed is logged, and the install still succeeds",
         %{home: home, target: target, version: version} do
      binary = cache_binary(home, version, target, 0o755)
      older = cache_binary(home, "0.13.0", target, 0o755)
      locked = Path.dirname(older)
      File.chmod!(locked, 0o500)
      on_exit(fn -> File.chmod(locked, 0o755) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, ^binary} = SidecarInstaller.install()
        end)

      assert File.regular?(older)
      assert log =~ "an older Computer Use helper could not be removed"
      assert log =~ version_dir(home, "0.13.0")
    end

    # Two at once would unpack into the same place. The lock is named here as
    # another install in this engine holds it.
    test "an install waits for the one already running", %{
      home: home,
      target: target,
      version: version
    } do
      binary = cache_binary(home, version, target, 0o755)
      older = cache_binary(home, "0.13.0", target, 0o755)
      running = {SidecarInstaller, self()}
      true = :global.set_lock(running, [node()])

      second = Task.async(fn -> SidecarInstaller.install() end)
      eventually(fn -> waits_for_a_lock?(second.pid) end)
      assert File.regular?(older), "the second install did not wait"

      true = :global.del_lock(running, [node()])
      assert {:ok, ^binary} = Task.await(second, @arrival_ms)
      refute File.exists?(version_dir(home, "0.13.0"))
    end
  end

  defp waits_for_a_lock?(pid) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, frames} -> Enum.any?(frames, &match?({:global, _, _, _}, &1))
      nil -> false
    end
  end

  defp eventually(check, left \\ div(@arrival_ms, 10))
  defp eventually(_check, 0), do: flunk("it never came to hold")

  defp eventually(check, left) do
    check.() || (Process.sleep(10) && eventually(check, left - 1))
  end

  test "the checksum gate passes for this host now that compux shipped", %{home: home} do
    # The pinned compux ref ships a populated checksum map for both released
    # targets (macos-aarch64, linux-x86_64), so the download no longer fails at
    # the checksum gate. The stub fetcher keeps the test hermetic: reaching it
    # proves the gate passed for this host's target; no bytes are fetched.
    assert {:error, :network_disabled_in_tests} =
             Compux.Binary.path(
               cache_dir: Path.join(home, "cache"),
               fetcher: fn _url -> {:error, :network_disabled_in_tests} end
             )
  end

  # compux's own fetcher dials with `:httpc` and would ignore the egress policy;
  # `install/0` hands it this one instead.
  describe "fetch_release/2" do
    test "returns the archive exactly as served" do
      archive = <<31, 139, 8, 0, 0, 0, 0, 0, 0, 3, 1, 2, 3>>

      adapter = fn request ->
        response =
          Req.Response.new(
            status: 200,
            headers: [{"content-type", "application/gzip"}, {"content-encoding", "gzip"}],
            body: archive
          )

        {request, response}
      end

      assert SidecarInstaller.fetch_release("https://github.test/compux.tar.gz", adapter: adapter) ==
               {:ok, archive}
    end

    test "keeps compux's error shapes for a refused or failed download" do
      not_found = fn request -> {request, Req.Response.new(status: 404, body: "")} end
      dropped = fn request -> {request, %Req.TransportError{reason: :closed}} end

      assert SidecarInstaller.fetch_release("https://github.test/x", adapter: not_found) ==
               {:error, {:http_status, 404}}

      assert SidecarInstaller.fetch_release("https://github.test/x", adapter: dropped) ==
               {:error, {:http_error, %Req.TransportError{reason: :closed}}}
    end

    test "is routed by the egress policy like every other request" do
      parent = self()

      adapter = fn request ->
        send(parent, {:steps, Keyword.keys(request.request_steps)})
        {request, Req.Response.new(status: 200, body: "ok")}
      end

      assert {:ok, "ok"} =
               SidecarInstaller.fetch_release("https://github.test/x", adapter: adapter)

      assert_receive {:steps, steps}
      assert :fermix_egress in steps
    end
  end
end
