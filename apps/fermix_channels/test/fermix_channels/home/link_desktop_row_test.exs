defmodule FermixChannels.Home.LinkDesktopRowTest do
  # A return (Always On's move back, and Restore here) stages the server's
  # home on the computer it left. A home off a server holds no computer yet
  # (M102 D6), so the staging drops every computer's row, that computer's own
  # among them, and keeps the phones.
  use ExUnit.Case, async: true

  alias FermixChannels.Home.Link
  alias FermixChannels.Mobile.DeviceStore
  alias FermixCore.Coding.Home.Route
  alias FermixCore.Computers
  alias FermixTestSupport.SafeRm

  setup do
    staging = SafeRm.make_tmp_dir!("link_desktop_row")
    on_exit(fn -> SafeRm.rm_rf!(staging) end)
    %{staging: staging}
  end

  # M97 §3.4: an Always On server's update reads who keeps its backups from
  # the computer rows; rows it cannot read are not known, never none, so the
  # update holds rather than install past a computer it could not see.
  test "with the desktop peers not running where they should, the computer rows are not known",
       %{staging: staging} do
    refute Process.whereis(FermixChannels.Desktop.Peers)
    assert Link.computer_rows(due(staging)) == {:error, :not_running}
  end

  # M97 F9: at a primary's start the computers are asked for before the
  # channels tree that holds the link is up, which is the boot and not a
  # rail that stopped; neither is ever none.
  test "before the channels tree has started, the computer rows are not started yet",
       %{staging: staging} do
    refute Process.whereis(FermixChannels.Desktop.Peers)
    assert FermixChannels.Application.started?()
    assert Link.computer_rows([started: false] ++ due(staging)) == {:error, :not_started}
    assert Link.computer_rows(due(staging)) == {:error, :not_running}
  end

  # A boot whose setup is not finished registers no transport, so the store
  # and the peers never start in it. That is no fault and nothing is unknown:
  # no session can be up, and the rows are the file's. A fresh computer, with
  # no file, has none, so Code shows no computer it cannot reach.
  test "a boot that holds the device transport for setup lists a fresh home's computers as none",
       %{staging: staging} do
    refute File.exists?(DeviceStore.store_path(staging))
    assert Link.computer_rows(held(staging)) == {:ok, []}
  end

  test "a boot that holds the device transport for setup lists each computer as away",
       %{staging: staging} do
    mac = row(:desktop, "orchard-mac")

    for attrs <- [mac, row(:phone, "Pixel 9")],
        do: {:ok, _device} = DeviceStore.add(attrs, root: staging)

    assert {:ok, [listed]} = Link.computer_rows(held(staging))
    assert listed.device_id == mac.device_id
    assert listed.name == "orchard-mac"
    assert listed.connected == false
    assert listed.since == nil
  end

  # `Mobile.Served` stops the subtree while the home serves nobody, and a
  # home with a computer is never that home.
  test "a home that serves nobody lists its computers as none", %{staging: staging} do
    {:ok, _device} = DeviceStore.add(row(:phone, "Pixel 9"), root: staging)

    nobody = [started: true, held: [], anyone_served: fn -> false end, root: staging]
    assert Link.computer_rows(nobody) == {:ok, []}
  end

  test "rows that cannot be read where the transport is held are not known",
       %{staging: staging} do
    File.mkdir_p!(Path.dirname(DeviceStore.store_path(staging)))
    File.write!(DeviceStore.store_path(staging), "not = [toml")

    assert {:error, reason} = Link.computer_rows(held(staging))
    assert {:error, ^reason} = DeviceStore.list(root: staging)
  end

  # What Code's hello reads (`Coding.Home.Route.targets/1`). A fresh computer
  # whose setup is not finished is told of no computer it cannot reach; rows
  # that are not known still say so, and name none.
  test "Code hears of no unreachable computer on a fresh home whose setup is not finished",
       %{staging: staging} do
    rows = fn state -> fn -> Computers.fetch(role: :primary, rows: fn -> state end) end end

    held = rows.(Link.computer_rows(held(staging)))
    assert Route.targets(%{local_id: "local", opts: [computers: held]}) == {%{}, [], []}

    unknown = rows.(Link.computer_rows(due(staging)))

    assert Route.targets(%{local_id: "local", opts: [computers: unknown]}) ==
             {%{}, [], [%{reason: :computers_unavailable}]}
  end

  test "drops every computer's row and keeps every phone's", %{staging: staging} do
    mac = row(:desktop, "orchard-mac")
    other = row(:desktop, "studio-mac")
    phones = [row(:phone, "Pixel 9"), row(:phone, "Pixel 8")]

    for attrs <- [mac, other | phones],
        do: {:ok, _device} = DeviceStore.add(attrs, root: staging)

    assert :ok = Link.drop_desktop_rows(staging)

    assert {:ok, devices} = DeviceStore.list(root: staging)
    assert Enum.sort(Enum.map(devices, & &1.name)) == ["Pixel 8", "Pixel 9"]
  end

  test "a list with no computer's row, or no list at all, has nothing to drop", %{
    staging: staging
  } do
    assert :ok = Link.drop_desktop_rows(staging)
    refute File.exists?(DeviceStore.store_path(staging))

    {:ok, _device} = DeviceStore.add(row(:phone, "Pixel 9"), root: staging)
    before = File.stat!(DeviceStore.store_path(staging), time: :posix)

    assert :ok = Link.drop_desktop_rows(staging)
    assert {:ok, [%{name: "Pixel 9"}]} = DeviceStore.list(root: staging)
    assert File.stat!(DeviceStore.store_path(staging), time: :posix).inode == before.inode
  end

  # E1 (D18): whether a home is an Always On server's is read from its file,
  # before the channels' running store starts, and from any home by its root.
  test "the desktop rows of a home are read from its file", %{staging: staging} do
    assert Link.home_desktops(staging) == {:ok, []}

    {:ok, _device} = DeviceStore.add(row(:phone, "Pixel 9"), root: staging)
    assert Link.home_desktops(staging) == {:ok, []}

    mac = row(:desktop, "orchard-mac")
    {:ok, _device} = DeviceStore.add(mac, root: staging)

    assert Link.home_desktops(staging) ==
             {:ok, [%{device_id: mac.device_id, name: "orchard-mac"}]}

    File.write!(DeviceStore.store_path(staging), "not = [toml")
    assert {:error, _reason} = Link.home_desktops(staging)
  end

  test "a list that cannot be read is named", %{staging: staging} do
    File.mkdir_p!(Path.dirname(DeviceStore.store_path(staging)))
    File.write!(DeviceStore.store_path(staging), "not = [toml")

    assert {:error, _reason} = Link.drop_desktop_rows(staging)
  end

  # This boot holds the subtree that has the store and the peers until setup
  # is finished; and one that should run it, for a home that serves someone.
  defp held(root),
    do: [
      started: true,
      held: [FermixChannels.Mobile.Supervisor],
      anyone_served: fn -> true end,
      root: root
    ]

  defp due(root), do: [started: true, held: [], anyone_served: fn -> true end, root: root]

  defp row(:desktop, name),
    do: %{
      device_id: uuid(),
      name: name,
      model: "macos desktop",
      noise_pk: :crypto.strong_rand_bytes(32),
      created_at: ~U[2031-05-01 10:00:00Z],
      kind: :desktop
    }

  defp row(:phone, name),
    do: %{
      device_id: uuid(),
      name: name,
      model: "Pixel 9",
      noise_pk: :crypto.strong_rand_bytes(32),
      created_at: ~U[2031-05-01 10:00:00Z],
      push_token: nil,
      last_seen: nil,
      apns_key_salt: :crypto.strong_rand_bytes(32)
    }

  defp uuid do
    <<a::32, b::16, c::16, d::16, e::48>> = :crypto.strong_rand_bytes(16)

    [a, b, c, d, e]
    |> Enum.zip([8, 4, 4, 4, 12])
    |> Enum.map_join("-", fn {value, width} ->
      value |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(width, "0")
    end)
  end
end
