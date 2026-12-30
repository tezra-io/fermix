defmodule Fermix.CLI.UpgradeCommandTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Fermix.CLI.UpgradeCommand

  defmodule ManagedUpgrade do
    def run, do: {:error, {:managed_install, :homebrew, "brew upgrade fermix"}}
  end

  defmodule PackagedUpgrade do
    @hint "sudo apt update && sudo apt upgrade fermix (Fedora and RHEL: " <>
            "sudo dnf upgrade fermix; openSUSE: sudo zypper update fermix)"

    def run, do: {:error, {:managed_install, :linux_package, @hint}}
  end

  defmodule AppUpgrade do
    @hint "Settings > Updates in the Fermix app"

    def run, do: {:error, {:managed_install, :linux_app, @hint}}

    def check do
      method = {:managed, :linux_app, @hint}
      {:ok, %{available: true, current: "0.23.0", latest: "0.24.0", install_method: method}}
    end
  end

  test "managed-install refusal names the restart step after the package manager" do
    {exit_code, output} = with_io(:stderr, fn -> UpgradeCommand.run([], ManagedUpgrade) end)

    assert exit_code == 2
    assert output =~ "managed by homebrew"
    assert output =~ "brew upgrade fermix"
    assert output =~ "`fermix restart`"
  end

  test "a packaged engine's refusal reads as words and carries every family" do
    {exit_code, output} = with_io(:stderr, fn -> UpgradeCommand.run([], PackagedUpgrade) end)

    assert exit_code == 2
    assert output =~ "managed by this machine's package manager"
    refute output =~ "linux_package"
    assert output =~ "sudo apt update && sudo apt upgrade fermix"
    assert output =~ "sudo dnf upgrade fermix"
    assert output =~ "sudo zypper update fermix"
    assert output =~ "`fermix restart`"
  end

  test "an engine from the Linux app's package is sent to the app, which restarts what it updates" do
    {exit_code, output} = with_io(:stderr, fn -> UpgradeCommand.run([], AppUpgrade) end)

    assert exit_code == 2

    assert output ==
             "fermix upgrade: the Fermix app updates this install; use Settings > Updates in the Fermix app\n"

    {exit_code, output} = with_io(fn -> UpgradeCommand.run(["--check"], AppUpgrade) end)
    assert exit_code == 0

    assert output =~
             "The Fermix app updates this install; use Settings > Updates in the Fermix app\n"
  end
end
