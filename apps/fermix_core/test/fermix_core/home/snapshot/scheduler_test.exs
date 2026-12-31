defmodule FermixCore.Home.Snapshot.SchedulerTest do
  # The cadence with an injected clock and timer: nothing waits on time. A tick
  # is delivered by hand with the token the scheduler planned, and a run goes
  # through the real capture into a stand-in target.
  use ExUnit.Case, async: true

  alias FermixCore.Home.Epoch
  alias FermixCore.Home.Snapshot.Recipient
  alias FermixCore.Home.Snapshot.Run
  alias FermixCore.Home.Snapshot.Scheduler
  alias FermixCore.Home.Snapshot.Status
  alias FermixTestSupport.SafeRm

  @boot ~U[2026-10-27 09:00:00Z]
  @wait 10_000

  defmodule FakeTarget do
    @moduledoc false
    @behaviour FermixCore.Home.Snapshot.Target

    @impl true
    def id, do: "fake"
    @impl true
    def label, do: "the stand-in"

    @impl true
    def configured(config) do
      case Keyword.get(config, :s3_bucket) do
        nil -> :not_configured
        bucket -> {:ok, %{bucket: bucket}}
      end
    end

    @impl true
    def destination(settings, _opts), do: "fake://#{settings.bucket}/"

    # The test process named in the run options is told what arrived; a
    # bucket named "refuse" refuses.
    @impl true
    def store(snapshot, %{bucket: bucket}, opts) do
      send(Keyword.fetch!(opts, :test), {:stored, snapshot, File.read!(snapshot.path)})

      case bucket do
        "refuse" -> {:error, {:refused, 403, "AccessDenied", "Access Denied"}}
        "asleep" -> {:waiting, :asleep}
        _kept -> {:ok, %{location: "fake://#{bucket}/#{snapshot.name}"}}
      end
    end

    @impl true
    def sentence({:refused, status, code, message}),
      do: "The stand-in refused it (#{status} #{code}): #{message}."

    def sentence(:asleep), do: "The stand-in is asleep; the snapshot waits for the next run."
  end

  # A second target, as the desktops are: on only once the section says
  # `late: true`, which stands for a desktop row the primary did not have at
  # boot.
  defmodule LateTarget do
    @moduledoc false
    @behaviour FermixCore.Home.Snapshot.Target

    @impl true
    def id, do: "late"
    @impl true
    def label, do: "the late one"

    @impl true
    def configured(config) do
      if Keyword.get(config, :late) == true, do: {:ok, %{}}, else: :not_configured
    end

    @impl true
    def destination(_settings, _opts), do: "late://"

    @impl true
    def store(snapshot, _settings, opts) do
      send(Keyword.fetch!(opts, :test), {:stored_late, snapshot.name})
      {:ok, %{location: "late://#{snapshot.name}"}}
    end

    @impl true
    def sentence(reason), do: "The late one could not take it: #{inspect(reason)}."
  end

  # A target still being sent to until the test says it is stored.
  defmodule HeldTarget do
    @moduledoc false
    @behaviour FermixCore.Home.Snapshot.Target

    @impl true
    def id, do: "held"
    @impl true
    def label, do: "the held one"
    @impl true
    def configured(_config), do: {:ok, %{}}
    @impl true
    def destination(_settings, _opts), do: "held://"

    @impl true
    def store(snapshot, _settings, opts) do
      send(Keyword.fetch!(opts, :test), {:sending, self()})

      receive do
        :stored -> {:ok, %{location: "held://#{snapshot.name}"}}
      end
    end

    @impl true
    def sentence(reason), do: "The held one could not take it: #{inspect(reason)}."
  end

  setup_all do
    %{pair: Recipient.generate()}
  end

  setup %{pair: pair} do
    tmp = SafeRm.make_tmp_dir!("snapshot_scheduler")
    on_exit(fn -> SafeRm.rm_rf!(tmp) end)

    home = Path.join(tmp, "home")
    File.mkdir_p!(home)
    File.write!(Path.join(home, "config.toml"), "[fermix_core]\n")
    :ok = Epoch.write(home, 2)

    {:ok, clock} = Agent.start_link(fn -> @boot end)
    {:ok, config} = Agent.start_link(fn -> configured(pair, "kept") end)

    %{home: home, clock: clock, config: config}
  end

  test "a home that never ran plans its first run five minutes after boot, and runs it",
       %{home: home} = context do
    scheduler = start!(context)

    assert_receive {:planned, {:tick, token}, 300_000}
    assert %{next_run_at: ~U[2026-10-27 09:05:00Z], running: false} = Scheduler.info(scheduler)
    assert {:ok, %{next_run_at: ~U[2026-10-27 09:05:00Z]}} = Status.read(home)

    advance(context, 300)
    send(scheduler, {:tick, token})

    assert_receive {:stored, snapshot, bytes}, @wait
    assert snapshot.epoch == 2
    assert snapshot.name == "20261027T090500Z-e2.fxsnap"
    assert byte_size(bytes) == snapshot.size

    # The next run is one interval after this one started.
    assert_receive {:planned, {:tick, _next}, delay}, @wait
    assert delay == 6 * 3_600_000

    assert {:ok, status} = Status.read(home)
    assert status.next_run_at == ~U[2026-10-27 15:05:00Z]

    assert %{
             last_attempt: %{result: :verified, location: "fake://kept/" <> _name},
             last_verified: %{epoch: 2, sha256: sha256},
             last_error: nil
           } = status.targets["fake"]

    assert sha256 == snapshot.sha256
    # The encrypted file went once the target had it.
    assert hidden(home) == []
  end

  # Companion protocol 6: the Always On summary runs while a backup does and
  # reads the newest backup, so a run tells the watch as it starts, and again
  # once the status file holds its end.
  test "a run tells the Always On watch as it starts, and after the status holds its end",
       %{home: home} = context do
    test = self()

    scheduler =
      start!(context,
        status_changed: fn ->
          send(test, {:status_changed, Status.read(home)})
          :ok
        end
      )

    assert_receive {:planned, {:tick, token}, _delay}
    _info = Scheduler.info(scheduler)
    refute_received {:status_changed, _status}

    advance(context, 300)
    send(scheduler, {:tick, token})

    assert_receive {:status_changed, {:ok, started}}, @wait
    refute Map.has_key?(started.targets, "fake")
    assert_receive {:status_changed, {:ok, status}}, @wait
    assert %{last_verified: %{epoch: 2}} = status.targets["fake"]
    refute_received {:status_changed, _again}
  end

  test "a failure is recorded with its sentence and retried at the next interval",
       %{config: config, pair: pair, home: home} = context do
    Agent.update(config, fn _ -> configured(pair, "refuse") end)
    scheduler = start!(context)
    assert_receive {:planned, {:tick, token}, _delay}

    advance(context, 300)
    send(scheduler, {:tick, token})
    assert_receive {:stored, _snapshot, _bytes}, @wait
    assert_receive {:planned, {:tick, _next}, delay}, @wait
    assert delay == 6 * 3_600_000

    assert {:ok, %{targets: %{"fake" => entry}}} = Status.read(home)
    assert entry.last_verified == nil
    assert entry.last_attempt.result == :failed
    assert entry.last_error == "The stand-in refused it (403 AccessDenied): Access Denied."
  end

  test "a target that cannot take it now is waiting, not failed, and keeps the verified point",
       %{config: config, pair: pair, home: home} = context do
    verified = %{
      at: ~U[2026-10-27 03:00:00Z],
      result: :verified,
      name: "n",
      epoch: 2,
      size: 1,
      sha256: String.duplicate("a", 64),
      location: "fake://asleep/n",
      error: nil
    }

    :ok = Status.write(home, Status.record(Status.empty(), "fake", verified))
    Agent.update(config, fn _ -> configured(pair, "asleep") end)
    scheduler = start!(context)
    assert_receive {:planned, {:tick, _first}, _delay}

    assert Scheduler.run_now(scheduler) == {:ok, :started}
    assert_receive {:stored, _snapshot, _bytes}, @wait
    assert_receive {:planned, {:tick, _next}, _delay}, @wait

    assert {:ok, %{targets: %{"fake" => entry}}} = Status.read(home)
    assert entry.last_attempt.result == :waiting

    assert entry.last_attempt.note ==
             "The stand-in is asleep; the snapshot waits for the next run."

    assert entry.last_error == nil
    assert entry.last_verified.at == ~U[2026-10-27 03:00:00Z]
  end

  test "each attempt records the recovery key it was written for",
       %{pair: pair, home: home} = context do
    scheduler = start!(context)
    assert_receive {:planned, {:tick, _first}, _delay}
    assert Scheduler.run_now(scheduler) == {:ok, :started}
    assert_receive {:stored, _snapshot, _bytes}, @wait
    assert_receive {:planned, {:tick, _next}, _delay}, @wait

    key_id = Base.encode16(Recipient.key_id(pair.public_key), case: :lower)
    assert {:ok, %{targets: %{"fake" => entry}}} = Status.read(home)
    assert entry.last_attempt.key_id == key_id
    assert entry.last_verified.key_id == key_id
  end

  test "the first boot after a move runs its first snapshot at once, then the boot delay holds",
       %{home: home} = context do
    :ok = Status.write(home, %{Status.empty() | run_at_boot: true})
    scheduler = start!(context)

    assert_receive {:planned, {:tick, token}, 0}
    send(scheduler, {:tick, token})
    assert_receive {:stored, _snapshot, _bytes}, @wait
    assert_receive {:planned, {:tick, _next}, _delay}, @wait

    # Asked once: a restart after it plans as any other boot does.
    assert {:ok, %{run_at_boot: false}} = Status.read(home)
  end

  # The desktops are a target the scheduler cannot name when it starts (the
  # channels' device store comes up after it): the first boot after a move
  # still runs at once, as soon as a target can take it.
  test "the first boot after a move with no target yet runs at once when one comes",
       %{home: home, config: config, pair: pair} = context do
    :ok = Status.write(home, %{Status.empty() | run_at_boot: true})
    Agent.update(config, fn _ -> [recipient: Recipient.encode(pair), interval_hours: 6] end)
    scheduler = start!(context)

    assert %{next_run_at: nil} = Scheduler.info(scheduler)
    refute_received {:planned, _tick, _delay}

    Agent.update(config, fn _ -> configured(pair, "kept") end)
    :ok = Scheduler.targets_changed(scheduler)

    assert_receive {:planned, {:tick, token}, 0}
    send(scheduler, {:tick, token})
    assert_receive {:stored, _snapshot, _bytes}, @wait
    assert {:ok, %{run_at_boot: false}} = Status.read(home)
  end

  test "a target that comes later plans from the last attempt, never sooner than the delay",
       %{config: config, pair: pair} = context do
    Agent.update(config, fn _ -> [recipient: Recipient.encode(pair), interval_hours: 6] end)
    scheduler = start!(context)
    refute_received {:planned, _tick, _delay}

    Agent.update(config, fn _ -> configured(pair, "kept") end)
    :ok = Scheduler.targets_changed(scheduler)

    assert_receive {:planned, {:tick, _token}, 300_000}
  end

  # M102 N11: the server's boot run went to S3 alone, its desktop not yet a
  # target; a desktop that connects after it is owed its first copy, so the
  # next run is due at once, never sooner than the boot delay.
  test "a target that comes after the boot run with no attempt of its own is planned at once",
       %{config: config, home: home} = context do
    :ok = Status.write(home, Status.record(Status.empty(), "fake", verified(@boot)))
    scheduler = start!(context, targets: [FakeTarget, LateTarget])
    assert_receive {:planned, {:tick, _first}, 21_600_000}

    Agent.update(config, &Keyword.put(&1, :late, true))
    :ok = Scheduler.targets_changed(scheduler)

    assert_receive {:planned, {:tick, _token}, 300_000}
  end

  # A desktop's last copy waited (it was not connected): once it connects,
  # that copy is owed, at once past the boot delay.
  test "a target whose last attempt waited is planned at once when it comes",
       %{config: config, pair: pair, home: home} = context do
    waited = %{verified(~U[2026-10-27 07:00:00Z]) | result: :waiting, location: nil}

    status =
      Status.empty()
      |> Status.record("fake", verified(~U[2026-10-27 07:00:00Z]))
      |> Status.record("late", waited)

    :ok = Status.write(home, status)
    Agent.update(config, fn _ -> Keyword.put(configured(pair, "kept"), :late, true) end)
    scheduler = start!(context, targets: [FakeTarget, LateTarget])
    assert_receive {:planned, {:tick, _first}, 14_400_000}

    advance(context, 600)
    :ok = Scheduler.targets_changed(scheduler)

    assert_receive {:planned, {:tick, _token}, 0}
  end

  # A desktop that connects while a run is going is held for that run's end,
  # which plans what it is owed (the server's boot run, its Mac 1.7 s behind).
  test "a target that comes during a run is planned at the run's end, not dropped",
       %{config: config, home: home} = context do
    :ok = Status.write(home, %{Status.empty() | run_at_boot: true})
    gate = self()

    run = fn root, section, targets, opts ->
      send(gate, {:running, self()})

      receive do
        :go -> Run.run(root, section, targets, opts)
      after
        30_000 -> :not_configured
      end
    end

    scheduler = start!(context, targets: [FakeTarget, LateTarget], run: run)
    assert_receive {:planned, {:tick, token}, 0}
    send(scheduler, {:tick, token})
    assert_receive {:running, task}, @wait

    Agent.update(config, &Keyword.put(&1, :late, true))
    :ok = Scheduler.targets_changed(scheduler)
    assert %{running: true} = Scheduler.info(scheduler)
    send(task, :go)

    assert_receive {:stored, _snapshot, _bytes}, @wait
    refute_received {:stored_late, _name}
    assert_receive {:planned, {:tick, _next}, 300_000}, @wait
    assert {:ok, %{targets: targets}} = Status.read(home)
    assert Map.keys(targets) == ["fake"]
  end

  # The owed plan follows a target that came, never a change of the section:
  # that still plans from the last attempt, so a computer that is away (and
  # sends no connect) cannot loop the runs.
  test "a change of the section still plans from the last attempt, whatever is owed",
       %{config: config, home: home} = context do
    :ok = Status.write(home, Status.record(Status.empty(), "fake", verified(@boot)))
    scheduler = start!(context, targets: [FakeTarget, LateTarget])
    assert_receive {:planned, {:tick, _first}, 21_600_000}

    Agent.update(config, &Keyword.put(&1, :late, true))
    :ok = Scheduler.config_changed(scheduler)

    assert_receive {:planned, {:tick, _token}, 21_600_000}
  end

  test "a restart plans from the last attempt, never sooner than the boot delay",
       %{home: home} = context do
    last = %{
      at: ~U[2026-10-27 07:00:00Z],
      result: :verified,
      name: "n",
      epoch: 2,
      size: 1,
      sha256: String.duplicate("a", 64),
      location: "fake://kept/n",
      error: nil
    }

    :ok = Status.write(home, Status.record(Status.empty(), "fake", last))
    _scheduler = start!(context)

    # 07:00 plus six hours is 13:00, four hours after this boot.
    assert_receive {:planned, {:tick, _token}, delay}
    assert delay == 4 * 3_600_000
  end

  test "one run at a time, run now, and nothing to do without a recipient",
       %{config: config} = context do
    gate = self()

    run = fn _home, _config, _targets, _opts ->
      send(gate, {:running, self()})

      receive do
        :finish -> :not_configured
      end
    end

    scheduler = start!(context, run: run)

    assert Scheduler.run_now(scheduler) == {:ok, :started}
    assert_receive {:running, task}, @wait
    assert Scheduler.run_now(scheduler) == {:error, :busy}
    assert %{running: true} = Scheduler.info(scheduler)

    # The section is cleared while the run is going; once the run ends there
    # is nothing to plan and nothing to run.
    Agent.update(config, fn _ -> [] end)
    monitor = Process.monitor(task)
    send(task, :finish)
    assert_receive {:DOWN, ^monitor, :process, ^task, _reason}, @wait

    assert Scheduler.run_now(scheduler) == {:error, :not_configured}
    assert %{running: false, next_run_at: nil} = Scheduler.info(scheduler)
  end

  # What a restart after an update waits for (`Home.RestartHold`): a run goes
  # from its capture until its last target is stored or failed, so one whose
  # snapshot is on its way to a target still counts, since when it started.
  test "says since when a run goes, until its last target is stored", context do
    scheduler = start!(context, targets: [FakeTarget, HeldTarget])
    assert_receive {:planned, {:tick, _first}, _delay}
    assert %{running: false, running_since: nil} = Scheduler.info(scheduler)

    assert Scheduler.run_now(scheduler) == {:ok, :started}
    assert_receive {:sending, run}, @wait
    assert_received {:stored, _snapshot, _bytes}
    advance(context, 900)
    assert %{running: true, running_since: @boot} = Scheduler.info(scheduler)

    send(run, :stored)
    assert_receive {:planned, {:tick, _next}, _delay}, @wait
    assert %{running: false, running_since: nil} = Scheduler.info(scheduler)
  end

  test "a run that crashed goes no longer", context do
    test = self()

    run = fn _home, _config, _targets, _opts ->
      send(test, {:running, self()})

      receive do
        :crash -> exit(:invented_crash)
      end
    end

    scheduler = start!(context, run: run)
    assert_receive {:planned, {:tick, _first}, _delay}
    assert Scheduler.run_now(scheduler) == {:ok, :started}
    assert_receive {:running, task}, @wait
    assert %{running_since: @boot} = Scheduler.info(scheduler)

    ExUnit.CaptureLog.capture_log(fn ->
      send(task, :crash)
      assert_receive {:planned, {:tick, _next}, _delay}, @wait
    end)

    assert %{running: false, running_since: nil} = Scheduler.info(scheduler)
  end

  # D18: the targets are S3 and the desktops on an Always On server's
  # primary, and none anywhere else, so a Mac primary whose settings name a
  # bucket schedules nothing and writes nothing.
  test "an Always On server's primary writes to S3 and its desktops; no other primary to any" do
    assert Scheduler.targets(:server) ==
             [
               FermixCore.Home.Snapshot.S3
               | Application.fetch_env!(:fermix_core, :snapshot_targets)
             ]

    assert Scheduler.targets({:not_server, :macos}) == []
    assert Scheduler.targets({:not_server, :no_desktop}) == []
  end

  test "a Mac primary with a bucket in its settings schedules nothing and writes nothing",
       context do
    scheduler = start!(context, targets: Scheduler.targets({:not_server, :macos}))

    refute_received {:planned, _message, _delay}
    assert %{next_run_at: nil, running: false} = Scheduler.info(scheduler)
    assert Scheduler.run_now(scheduler) == {:error, :not_configured}
    refute_received {:stored, _snapshot, _bytes}
  end

  test "a stale tick does nothing", context do
    scheduler = start!(context)
    assert_receive {:planned, {:tick, _token}, _delay}

    send(scheduler, {:tick, make_ref()})
    assert %{running: false} = Scheduler.info(scheduler)
    refute_received {:stored, _snapshot, _bytes}
  end

  test "a run with no target on and no recipient is not configured", %{home: home, pair: pair} do
    assert Run.run(home, [], [FakeTarget], []) == :not_configured
    assert Run.run(home, [s3_bucket: "kept"], [FakeTarget], []) == :not_configured

    assert Run.run(home, [recipient: Recipient.encode(pair)], [FakeTarget], []) ==
             :not_configured
  end

  test "a capture that fails is every target's failure, in the capture's words",
       %{home: home, pair: pair} do
    SafeRm.rm!(Epoch.path(home))

    assert {:ok, %{written: nil, outcomes: [{FakeTarget, {:error, sentence}}]}} =
             Run.run(home, configured(pair, "kept"), [FakeTarget], test: self())

    assert sentence == "The home has no primary epoch yet, so there is nothing to snapshot."
  end

  # M75 lean v1 §7: once the newest verified backup passes seven days the
  # phones are told, once, in the summary's words; a later backup that grows
  # as old is told again. The push is a seam; the clock is the test's.
  describe "the backup a week old" do
    test "is told to the phones once per occurrence",
         %{config: config, pair: pair, home: home} = context do
      :ok =
        Status.write(
          home,
          Status.record(Status.empty(), "fake", verified(~U[2026-10-20 08:00:00Z]))
        )

      Agent.update(config, fn _ -> configured(pair, "asleep") end)
      scheduler = start!(context, notify: pushed_to(self()))
      assert_receive {:planned, {:tick, _first}, _delay}

      run_once(scheduler)

      assert_receive {:pushed,
                      "Your last backup is 7 days old. It runs when your Mac is online: open " <>
                        "Fermix on your Mac to back up now."}

      assert {:ok, %{stale_notice: ~U[2026-10-20 08:00:00Z]}} = Status.read(home)
      run_once(scheduler)
      refute_received {:pushed, _sentence}

      # A new backup lands, and in its turn grows eight days old.
      Agent.update(config, fn _ -> configured(pair, "kept") end)
      run_once(scheduler)
      refute_received {:pushed, _sentence}
      advance(context, 8 * 86_400)
      Agent.update(config, fn _ -> configured(pair, "asleep") end)
      run_once(scheduler)
      assert_receive {:pushed, "Your last backup is 8 days old." <> _rest}
    end

    test "a push the phones did not get is tried again at the next run, and logged",
         %{config: config, pair: pair, home: home} = context do
      :ok =
        Status.write(
          home,
          Status.record(Status.empty(), "fake", verified(~U[2026-10-19 08:00:00Z]))
        )

      Agent.update(config, fn _ -> configured(pair, "asleep") end)
      test = self()

      notify = fn sentence, _key ->
        send(test, {:pushed, sentence})
        {:error, :phones_off}
      end

      scheduler = start!(context, notify: notify)
      assert_receive {:planned, {:tick, _first}, _delay}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          run_once(scheduler)
          assert_receive {:pushed, "Your last backup is 8 days old." <> _rest}
        end)

      assert log =~ "phones_off"
      assert {:ok, %{stale_notice: nil}} = Status.read(home)
      run_once(scheduler)
      assert_receive {:pushed, "Your last backup is 8 days old." <> _rest}
    end

    test "a backup under a week old, and none at all, tell nothing", context do
      %{config: config, pair: pair, home: home} = context
      Agent.update(config, fn _ -> configured(pair, "asleep") end)
      scheduler = start!(context, notify: pushed_to(self()))
      assert_receive {:planned, {:tick, _first}, _delay}

      run_once(scheduler)

      :ok =
        Status.write(
          home,
          Status.record(Status.empty(), "fake", verified(~U[2026-10-20 09:30:00Z]))
        )

      run_once(scheduler)
      refute_received {:pushed, _sentence}
    end
  end

  defp pushed_to(test) do
    fn sentence, key ->
      assert key =~ ~r/\Abackup_stale:2026-10-\d\dT\d\d:\d\d:\d\dZ\z/
      send(test, {:pushed, sentence})
      :ok
    end
  end

  # One run now, waited out to its next plan, which comes after any push.
  defp run_once(scheduler) do
    assert Scheduler.run_now(scheduler) == {:ok, :started}
    assert_receive {:stored, _snapshot, _bytes}, @wait
    assert_receive {:planned, {:tick, _next}, _delay}, @wait
  end

  defp verified(at) do
    %{
      at: at,
      result: :verified,
      name: "n",
      epoch: 2,
      size: 1,
      sha256: String.duplicate("a", 64),
      location: "fake://kept/n",
      error: nil
    }
  end

  defp start!(context, extra \\ []) do
    test = self()
    %{home: home, clock: clock, config: config} = context

    defaults =
      [
        name: nil,
        home: home,
        config: fn -> Agent.get(config, & &1) end,
        targets: [FakeTarget],
        now: fn -> Agent.get(clock, & &1) end,
        timer: fn message, delay ->
          send(test, {:planned, message, delay})
          make_ref()
        end,
        run_opts: [test: test, host: "macos-aarch64"]
      ]

    start_supervised!({Scheduler, Keyword.merge(defaults, extra)})
  end

  defp configured(pair, bucket),
    do: [recipient: Recipient.encode(pair), s3_bucket: bucket, interval_hours: 6]

  defp advance(%{clock: clock}, seconds),
    do: Agent.update(clock, &DateTime.add(&1, seconds, :second))

  defp hidden(home) do
    case File.ls(Path.join(home, "snapshots")) do
      {:ok, names} -> Enum.filter(names, &String.starts_with?(&1, "."))
      {:error, :enoent} -> []
    end
  end
end
