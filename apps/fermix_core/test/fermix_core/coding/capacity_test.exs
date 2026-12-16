defmodule FermixCore.Coding.CapacityTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Capacity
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
