defmodule FermixCore.Coding.CapacityTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Executor.Capacity
  alias FermixCore.Computers.Facts

  @gib 1_073_741_824
  test "total bytes, no rounding, no ceiling and no guess for a missing measurement" do
    for {gb, expected} <- [{1, 1}, {2, 1}, {3, 1}, {8, 4}, {16, 8}, {128, 64}, {130, 65}] do
      assert {:ok, ^expected} = Capacity.limit(gb * @gib)
    end

    assert {:ok, 1} = Capacity.limit(4 * @gib - 1)
    assert {:ok, 2} = Capacity.limit(4 * @gib)

    for invalid <- [0, nil, -1, "0", 1.2] do
      assert {:error, :code_capacity_unavailable} = Capacity.limit(invalid)
    end
  end

  test "the Linux boot measurement uses a container's effective total even if meminfo is the VM's" do
    files = %{
      "/proc/meminfo" => "MemTotal: 8122268 kB\n",
      "/proc/self/cgroup" => "0::/\n",
      "/proc/self/mountinfo" => "146 145 0:41 / /sys/fs/cgroup ro - cgroup2 cgroup rw\n",
      "/sys/fs/cgroup/memory.max" => "2147483648\n"
    }

    assert {:ok, bytes} = Capacity.linux(reader(files))
    assert bytes == 2 * @gib
    assert {:ok, 1} = Capacity.limit(bytes)

    assert {:ok, total} =
             Capacity.linux(reader(Map.put(files, "/sys/fs/cgroup/memory.max", "max\n")))

    assert total == 8_122_268 * 1024

    for invalid <- ["0\n", "unknown\n", {:error, :eacces}] do
      assert {:error, :code_capacity_unavailable} =
               Capacity.linux(reader(Map.put(files, "/sys/fs/cgroup/memory.max", invalid)))
    end
  end

  test "parent limits apply to a system service in either cgroup hierarchy" do
    base = %{
      "/proc/meminfo" => "MemTotal: 16777216 kB\n",
      "/proc/self/cgroup" => "0::/user.slice/fermix.service\n",
      "/proc/self/mountinfo" => "1 0 0:2 / /cg rw - cgroup2 cgroup rw\n",
      "/cg/user.slice/memory.max" => "4294967296\n",
      "/cg/user.slice/fermix.service/memory.max" => "max"
    }

    assert {:ok, bytes} = Capacity.linux(reader(base))
    assert bytes == 4 * @gib

    legacy =
      Map.merge(base, %{
        "/proc/self/cgroup" => "8:cpu:/group\n7:memory:/group/service\n",
        "/proc/self/mountinfo" => "1 0 0:9 /group /cg/memory rw - cgroup cgroup rw,memory\n",
        "/cg/memory/service/memory.limit_in_bytes" => "8589934592\n"
      })

    assert {:ok, legacy_bytes} = Capacity.linux(reader(legacy))
    assert legacy_bytes == 8 * @gib

    assert {:error, :code_capacity_unavailable} =
             Capacity.linux(reader(Map.put(base, "/proc/self/cgroup", "0::/../../foreign")))
  end

  test "the macOS boot measurement asks sysctl once through the bounded command runner" do
    test = self()

    run = fn answer ->
      fn executable, args, opts ->
        send(test, {:ran, executable, args, opts})
        answer
      end
    end

    sized = {:ok, %{exit: 0, stdout: "17179869184\n", truncated?: false}}
    assert {:ok, bytes} = Capacity.macos(run.(sized))
    assert bytes == 16 * @gib
    assert_received {:ran, "/usr/sbin/sysctl", ["-n", "hw.memsize"], opts}
    # Boot runs before the supervised command host exists.
    assert opts[:supervised] == false
    assert is_integer(opts[:timeout_ms]) and opts[:timeout_ms] <= 10_000

    for answer <- [
          {:ok, %{exit: 1, stdout: "unknown oid\n", truncated?: false}},
          {:error, {:timeout, 5_000}},
          {:error, {:executable_not_found, "/usr/sbin/sysctl"}}
        ] do
      assert {:error, :code_capacity_unavailable} = Capacity.macos(run.(answer))
    end
  end

  defp reader(files) do
    fn path ->
      case Map.get(files, path, {:error, :enoent}) do
        text when is_binary(text) -> {:ok, text}
        error -> error
      end
    end
  end

  test "read one boot value regardless of subsequent memory pressure and offer refreshes" do
    assert {:ok, bytes} =
             Capacity.parse(:linux, "MemTotal:        8388608 kB\nMemFree:        0 kB\n")

    assert bytes == 8 * @gib
    assert {:ok, ^bytes} = Capacity.parse(:macos, "8589934592\n")
    assert {:error, :code_capacity_unavailable} = Capacity.parse(:linux, "MemFree: 8388608 kB\n")
    assert {:error, :code_capacity_unavailable} = Capacity.parse(:macos, "0\n")

    for _i <- 1..3 do
      facts =
        Facts.read(
          os: :other,
          arch: "arm64",
          helpers: %{},
          permissions: %{},
          landlock: :not_asked,
          sandbox_mode: :standard,
          roots: [],
          home: "/test",
          recorder: false,
          recording: false,
          screen: nil,
          total_memory_bytes: bytes
        )

      assert facts.total_memory_bytes == bytes
      assert facts.code_session_limit == 4
    end
  end
end
