defmodule FermixCore.Coding.BootIdentityTest do
  # WP5: the boot of this computer the engine runs in, read on each system
  # through its own source, with no host read: the platform, the command and
  # the file are the test's.
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.BootIdentity

  @uuid "6F1B4C2A-0D3E-4A5B-9C8D-7E6F5A4B3C2D"

  defp no_file(path), do: flunk("read #{path}")
  defp no_command(exe, _args, _opts), do: flunk("ran #{exe}")

  test "macOS says it through sysctl, bounded and unsupervised" do
    run = fn exe, args, opts ->
      assert exe == "/usr/sbin/sysctl"
      assert args == ["-n", "kern.bootsessionuuid"]
      assert opts[:supervised] == false
      assert opts[:timeout_ms] == 5_000
      {:ok, %{exit: 0, stdout: @uuid <> "\n"}}
    end

    assert BootIdentity.read({:unix, :darwin}, run, &no_file/1) == {:ok, @uuid}
  end

  test "Linux says it through the kernel's boot id file" do
    read = fn "/proc/sys/kernel/random/boot_id" -> {:ok, "5d0c-41aa\n"} end
    assert BootIdentity.read({:unix, :linux}, &no_command/3, read) == {:ok, "5d0c-41aa"}
  end

  test "an identity that cannot be read is an error with its reason" do
    failed = fn _exe, _args, _opts -> {:ok, %{exit: 1, stdout: ""}} end
    timed_out = fn _exe, _args, _opts -> {:error, :timeout} end
    empty = fn _exe, _args, _opts -> {:ok, %{exit: 0, stdout: "\n"}} end

    assert BootIdentity.read({:unix, :darwin}, failed, &no_file/1) ==
             {:error, {:boot_identity_exit, 1}}

    assert BootIdentity.read({:unix, :darwin}, timed_out, &no_file/1) == {:error, :timeout}

    assert BootIdentity.read({:unix, :darwin}, empty, &no_file/1) ==
             {:error, :empty_boot_identity}

    assert BootIdentity.read({:unix, :linux}, &no_command/3, fn _ -> {:error, :enoent} end) ==
             {:error, :enoent}

    assert BootIdentity.read({:win32, :nt}, &no_command/3, &no_file/1) ==
             {:error, {:unsupported_platform, {:win32, :nt}}}
  end
end
