defmodule FermixChannels.Mobile.PushRestartTest do
  # NOTIFY_ON_ACKNOWLEDGEMENT test 26, at the phone subtree: a reply's push
  # task holds a connected phone and is cut inside its one wait, as an engine
  # stop cuts it, by the push tasks' supervisor ending. When they start again
  # the start-up check, the child after them, finds the row (its cursor never
  # moved) and its task pushes the phone. Everything is real but the push
  # service and the phone's connection: the timeline and its cursor, the two
  # steps, the check and the rest_for_one. A daemon stopped and started takes
  # the same path through the subtree's first start.
  use ExUnit.Case, async: true

  alias FermixChannels.Channels.Mobile
  alias FermixChannels.Mobile.DeviceStore.Device
  alias FermixChannels.Mobile.Push
  alias FermixChannels.Mobile.PushResume
  alias FermixCore.Companion.Timeline
  alias FermixCore.Memory.Repo

  test "a push cut inside its wait reaches the phone once the push tasks start again" do
    store_opts = start_repo()
    test_pid = self()
    tasks = :"push_restart_tasks_#{System.unique_integer([:positive])}"
    waits = start_supervised!({Agent, fn -> 0 end})

    notify = fn profile, server_seq, preview ->
      Push.notify(profile, server_seq, preview, push_opts(store_opts, waits, test_pid))
    end

    launcher = &Task.Supervisor.start_child(tasks, &1)

    schedule = fn profile, server_seq, opts ->
      Mobile.schedule_push(profile, server_seq, opts ++ [push: notify])
    end

    children = [
      {Task.Supervisor, name: tasks},
      {PushResume, store_opts: store_opts, push_launcher: launcher, schedule_push: schedule}
    ]

    # The subtree starts on an empty timeline: nothing to resume.
    supervisor =
      start_supervised!(%{
        id: :push_restart_tree,
        start: {Supervisor, :start_link, [children, [strategy: :rest_for_one]]},
        type: :supervisor
      })

    refute_received {:waiting, _count}

    # The live path: the reply's task holds the connected phone, and waits.
    assert {:ok, %{server_seq: seq}} =
             Timeline.append("main", %{role: "assistant", content: "the reply"}, store_opts)

    :ok = schedule.("main", seq, store: Timeline, store_opts: store_opts, push_launcher: launcher)
    assert_receive {:waiting, 1}
    refute_received {:pushed, _address}

    # The stop, inside the wait: the task goes with its supervisor, and the
    # cursor never moved, so the check that starts after them resumes it.
    tasks |> Process.whereis() |> Process.exit(:kill)
    assert_receive {:waiting, 2}
    assert_receive {:pushed, "fcm-pixel"}
    # The task moves the cursor once its push has returned.
    await_cursor(store_opts, seq)
    assert Process.alive?(supervisor)
    refute_received {:pushed, _address}
  end

  # The phone is connected and has acknowledged nothing, so each task holds
  # it. The first wait never ends (the stop ends it); every later one does.
  defp push_opts(store_opts, waits, test_pid) do
    [
      config: [enabled: false],
      acked_devices: fn "main" -> {:ok, [{"pixel", 0}]} end,
      read_frontier: fn profile -> Timeline.read_frontier(profile, store_opts) end,
      list_devices: fn -> {:ok, [pixel()]} end,
      wait: fn _ms ->
        count = Agent.get_and_update(waits, &{&1 + 1, &1 + 1})
        send(test_pid, {:waiting, count})
        if count == 1, do: Process.sleep(:infinity), else: :ok
      end,
      relay_send: fn subscription, _plaintext, _ttl_s, _opts ->
        send(test_pid, {:pushed, subscription.address})
        :ok
      end,
      report_relay: fn _outcome -> :ok end,
      update_device: fn _id, _attrs -> flunk("a registration was cleared") end
    ]
  end

  # Bounded: 200 looks, 10 ms apart, the suite's 2 s arrival bound.
  defp await_cursor(store_opts, seq, tries \\ 200)
  defp await_cursor(_store_opts, seq, 0), do: flunk("the cursor never reached #{seq}")

  defp await_cursor(store_opts, seq, tries) do
    case Timeline.push_cursor("main", store_opts) do
      {:ok, ^seq} ->
        :ok

      {:ok, _before} ->
        Process.sleep(10)
        await_cursor(store_opts, seq, tries - 1)
    end
  end

  defp pixel do
    {noise_pk, _private} = :crypto.generate_key(:ecdh, :x25519)
    {p256dh, _private} = :crypto.generate_key(:ecdh, :prime256v1)

    %Device{
      device_id: "pixel",
      name: "pixel",
      model: "Pixel",
      noise_pk: noise_pk,
      push_token: "fcm-pixel",
      created_at: ~U[2026-12-11 00:00:00Z],
      last_seen: nil,
      apns_key_salt: :binary.copy(<<52>>, 32),
      platform: "android",
      push_service: "fcm",
      push_p256dh: p256dh,
      push_auth: :crypto.strong_rand_bytes(16)
    }
  end

  defp start_repo do
    unique = System.unique_integer([:positive])
    db_path = Path.join(System.tmp_dir!(), "fermix-push-restart-#{unique}.db")
    repo = :"push_restart_repo_#{unique}"

    start_supervised!({Repo, name: repo, enabled: true, database_path: db_path})

    on_exit(fn ->
      Enum.each([db_path, "#{db_path}-wal", "#{db_path}-shm"], &FermixTestSupport.SafeRm.rm/1)
    end)

    [repo: repo, agent_id: "agent-a", owner_id: "owner-a"]
  end
end
