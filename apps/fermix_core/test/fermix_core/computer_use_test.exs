defmodule FermixCore.ComputerUseTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.Computers.Switches
  alias FermixCore.ComputerUse

  # A stand-in for `SidecarInstaller` so these tests never touch the network.
  # Behaviour is driven by an Agent set up per test; `install/0` records that it
  # was called and can be told to delay (to exercise the bound) or
  # return an error (to exercise fail-soft).
  defmodule InstallerStub do
    use Agent

    def start_link(state) do
      Agent.start_link(fn -> Map.put(state, :install_calls, 0) end, name: __MODULE__)
    end

    def installed?, do: Agent.get(__MODULE__, & &1.installed?)

    def install do
      Agent.update(__MODULE__, &Map.update!(&1, :install_calls, fn n -> n + 1 end))
      state = Agent.get(__MODULE__, & &1)
      if delay = state[:install_delay_ms], do: Process.sleep(delay)
      if state[:install_raise], do: raise("sidecar install blew up")
      state.install_result
    end

    def install_calls, do: Agent.get(__MODULE__, & &1.install_calls)
  end

  setup do
    for key <- [:computer_use, :computer] do
      prev = Application.get_env(:fermix_core, key)

      on_exit(fn ->
        case prev do
          nil -> Application.delete_env(:fermix_core, key)
          value -> Application.put_env(:fermix_core, key, value)
        end
      end)
    end

    :ok
  end

  defp enable_cu(enabled?),
    do: Application.put_env(:fermix_core, :computer_use, enabled: enabled?)

  defp start_stub(state) do
    {:ok, _pid} = start_supervised({InstallerStub, state})
    :ok
  end

  # One switch on a linked computer: only its server uses the screen there, so
  # the switch that lets it in is computer use's own.
  test "a linked computer is switched on by the switch that lets its server use the screen" do
    for {own, switches, on?} <- [
          {false, Switches.only([:computer_use]), true},
          {true, Switches.only([:browser]), false},
          {true, Switches.only([:computer_use], enabled: false), false},
          {true, Switches.only([:computer_use], reviewed: false), false}
        ] do
      enable_cu(own)
      Application.put_env(:fermix_core, :computer, switches)

      assert ComputerUse.enabled?(role: :device) == on?, inspect(switches)
      assert ComputerUse.enabled?(role: :primary) == own
      assert ComputerUse.enabled?(role: nil) == own, "a verb that booted no engine"
    end
  end

  test "does not download the sidecar when computer-use is disabled" do
    enable_cu(false)
    :ok = start_stub(%{installed?: false, install_result: {:ok, "/unused"}})

    assert :unwanted == ComputerUse.ensure_sidecar_installed(installer: InstallerStub)
    assert InstallerStub.install_calls() == 0
  end

  test "does not download when the matching sidecar is already installed" do
    enable_cu(true)
    :ok = start_stub(%{installed?: true, install_result: {:ok, "/unused"}})

    assert :present == ComputerUse.ensure_sidecar_installed(installer: InstallerStub)
    assert InstallerStub.install_calls() == 0
  end

  test "downloads the sidecar when enabled and the matching version is missing" do
    enable_cu(true)
    :ok = start_stub(%{installed?: false, install_result: {:ok, "/cache/0.5.1/compux"}})

    assert :installed == ComputerUse.ensure_sidecar_installed(installer: InstallerStub)
    assert InstallerStub.install_calls() == 1
  end

  test "stays fail-soft (says it failed, does not raise) when the download errors" do
    enable_cu(true)
    :ok = start_stub(%{installed?: false, install_result: {:error, :network_unreachable}})

    assert :failed == ComputerUse.ensure_sidecar_installed(installer: InstallerStub)
    assert InstallerStub.install_calls() == 1
  end

  test "stays fail-soft (says it failed, does not raise) when the download itself raises" do
    enable_cu(true)
    :ok = start_stub(%{installed?: false, install_result: {:ok, "/unused"}, install_raise: true})

    assert :failed == ComputerUse.ensure_sidecar_installed(installer: InstallerStub)
    assert InstallerStub.install_calls() == 1
  end

  test "is bounded and fail-soft when the download hangs past the timeout" do
    enable_cu(true)

    :ok =
      start_stub(%{
        installed?: false,
        install_result: {:ok, "/slow"},
        install_delay_ms: :infinity
      })

    log =
      capture_log(fn ->
        opts = [installer: InstallerStub, timeout_ms: 100]
        assert ComputerUse.ensure_sidecar_installed(opts) == :failed
      end)

    assert log =~ "timed out at boot"
  end
end
