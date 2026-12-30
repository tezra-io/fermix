defmodule FermixCore.Coding.BootIdentityTest do
  # WP5: the boot of this computer the engine runs in, read on each system
  # through its own source, with no host read: the platform, the command and
  # the file are the test's.
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.BootIdentity

  @uuid "6F1B4C2A-0D3E-4A5B-9C8D-7E6F5A4B3C2D"

  defp no_file(path), do: flunk("read #{path}")

  # The kernel's boot id, and process 1's stat line with `start` as its
  # start time (field 22), its name holding a space and parentheses.
  defp linux_files(start) do
    fn
      "/proc/sys/kernel/random/boot_id" ->
        {:ok, "5d0c-41aa\n"}

      "/proc/1/stat" ->
        {:ok,
         "1 (an (odd) init) S 0 1 1 0 -1 4194560 46 503 1 16 1 2 47 30 20 0 1 0 #{start} " <>
           "25313280 3164 18446744073709551615 1 1 0 0 0 0 0 4096 1260 0 0 0 17 3 0 0 0 0 0\n"}
    end
  end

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

  test "Linux says it through the kernel's boot id and the start of its first process" do
    assert BootIdentity.read({:unix, :linux}, &no_command/3, linux_files(4_812)) ==
             {:ok, "5d0c-41aa:4812"}
  end

  # A container started again with a fresh process namespace keeps the
  # kernel's boot id, yet its restart ended every process in it, and a
  # recorded group number may since name another: the start of its first
  # process, counted from the kernel's boot, tells the two apart.
  test "on Linux a fresh process namespace under the same kernel is another boot" do
    first = BootIdentity.read({:unix, :linux}, &no_command/3, linux_files(4_812))
    again = BootIdentity.read({:unix, :linux}, &no_command/3, linux_files(4_812))
    restarted = BootIdentity.read({:unix, :linux}, &no_command/3, linux_files(90_377))

    assert {:ok, id} = first
    assert again == first
    assert {:ok, other} = restarted
    refute other == id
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

    # Process 1 hidden from this account (hidepid), or a line with no start.
    hidden = fn
      "/proc/1/stat" -> {:error, :eacces}
      path -> linux_files(1).(path)
    end

    cut = fn
      "/proc/1/stat" -> {:ok, "1 (init) S 0 1 1\n"}
      path -> linux_files(1).(path)
    end

    blank = fn
      "/proc/sys/kernel/random/boot_id" -> {:ok, "\n"}
      path -> linux_files(1).(path)
    end

    assert BootIdentity.read({:unix, :linux}, &no_command/3, hidden) == {:error, :eacces}

    assert BootIdentity.read({:unix, :linux}, &no_command/3, blank) ==
             {:error, :empty_boot_identity}

    assert BootIdentity.read({:unix, :linux}, &no_command/3, cut) ==
             {:error, :invalid_first_process_stat}

    assert BootIdentity.read({:win32, :nt}, &no_command/3, &no_file/1) ==
             {:error, {:unsupported_platform, {:win32, :nt}}}
  end
end
