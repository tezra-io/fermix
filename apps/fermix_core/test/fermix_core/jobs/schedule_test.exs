defmodule FermixCore.Jobs.ScheduleTest do
  use ExUnit.Case, async: true

  alias FermixCore.Jobs.Schedule

  describe "parse/2 cron timezone evaluation" do
    test "cron fields are matched against the job's local wall-clock, not UTC" do
      # 2026-06-15 00:00:00Z; America/New_York is EDT (UTC-4) in June.
      now = ~U[2026-06-15 00:00:00Z]

      {:ok, parsed} = Schedule.parse("0 9 * * *", timezone: "America/New_York", now: now)

      # 09:00 EDT == 13:00 UTC. The stored instant is UTC; matching is local.
      assert parsed.next_run_at == ~U[2026-06-15 13:00:00Z]
      assert parsed.kind == "cron"
      assert parsed.timezone == "America/New_York"
    end

    test "UTC cron is unaffected" do
      now = ~U[2026-06-15 00:00:00Z]
      {:ok, parsed} = Schedule.parse("0 9 * * *", timezone: "UTC", now: now)
      assert parsed.next_run_at == ~U[2026-06-15 09:00:00Z]
    end

    test "the same wall-clock cron shifts across the DST boundary" do
      # Winter: EST (UTC-5) -> 09:00 local == 14:00 UTC.
      {:ok, winter} =
        Schedule.parse("0 9 * * *", timezone: "America/New_York", now: ~U[2026-01-15 00:00:00Z])

      assert winter.next_run_at == ~U[2026-01-15 14:00:00Z]

      # Summer: EDT (UTC-4) -> 09:00 local == 13:00 UTC.
      {:ok, summer} =
        Schedule.parse("0 9 * * *", timezone: "America/New_York", now: ~U[2026-06-15 00:00:00Z])

      assert summer.next_run_at == ~U[2026-06-15 13:00:00Z]
    end

    test "a wall-clock time the zone skips waits for the next day that has it" do
      # 02:30 is not there on 2027-03-14 in New York, which goes from 02:00 to 03:00.
      {:ok, parsed} =
        Schedule.parse("30 2 * * *", timezone: "America/New_York", now: ~U[2027-03-14 05:00:00Z])

      assert parsed.next_run_at == ~U[2027-03-15 06:30:00Z]
    end

    test "a zone that moves its clocks by half an hour misses no run of that night" do
      zone = "Australia/Lord_Howe"

      # 2027-10-03 goes from 02:00 (UTC+10:30) to 02:30 (UTC+11).
      {:ok, spring} = Schedule.parse("45 2 * * *", timezone: zone, now: ~U[2027-10-02 14:00:00Z])
      assert spring.next_run_at == ~U[2027-10-02 15:45:00Z]

      # 2027-04-04 goes from 02:00 (UTC+11) back to 01:30 (UTC+10:30), so 01:45 comes twice.
      {:ok, first} = Schedule.parse("45 1 * * *", timezone: zone, now: ~U[2027-04-03 13:00:00Z])
      assert first.next_run_at == ~U[2027-04-03 14:45:00Z]
      {:ok, again} = Schedule.parse("45 1 * * *", timezone: zone, now: first.next_run_at)
      assert again.next_run_at == ~U[2027-04-03 15:15:00Z]
    end

    test "an unknown timezone is rejected loudly" do
      assert {:error, {:invalid_timezone, "Mars/Olympus_Mons"}} =
               Schedule.parse("0 9 * * *",
                 timezone: "Mars/Olympus_Mons",
                 now: ~U[2026-06-15 00:00:00Z]
               )
    end
  end

  describe "parse/2 a run far off" do
    test "a yearly schedule goes on through a leap year" do
      # The run after this one is 366 days on.
      now = ~U[2028-01-01 03:00:00Z]
      assert {:ok, parsed} = Schedule.parse("0 3 1 1 *", now: now)
      assert parsed.next_run_at == ~U[2029-01-01 03:00:00Z]
    end

    test "a day only a leap year has is waited for, over a century without one too" do
      assert {:ok, parsed} = Schedule.parse("0 9 29 2 *", now: ~U[2026-06-15 00:00:00Z])
      assert parsed.next_run_at == ~U[2028-02-29 09:00:00Z]
      assert {:ok, parsed} = Schedule.parse("0 9 29 2 *", now: ~U[2096-02-29 09:00:00Z])
      assert parsed.next_run_at == ~U[2104-02-29 09:00:00Z]
    end

    test "a day no month has is refused" do
      assert {:error, {:invalid_schedule, "0 9 31 2 *"}} =
               Schedule.parse("0 9 31 2 *", now: ~U[2026-06-15 00:00:00Z])
    end

    # A turn of the model waits for it, as do the jobs due beside this one. Counted in the
    # work done, which no busy computer changes.
    test "it is found without a look at each minute until then" do
      now = ~U[2027-01-01 03:00:00Z]
      parse = fn -> Schedule.parse("0 3 1 1 *", timezone: "America/New_York", now: now) end
      parse.()

      {:reductions, before} = Process.info(self(), :reductions)
      assert {:ok, %{next_run_at: ~U[2027-01-01 08:00:00Z]}} = parse.()

      assert {:ok, _} =
               Schedule.parse("0 3 1 1 *",
                 timezone: "America/New_York",
                 now: ~U[2027-01-01 08:00:00Z]
               )

      {:reductions, later} = Process.info(self(), :reductions)
      assert later - before < 1_000_000
    end
  end

  describe "parse/2 cron field grammar" do
    @midnight ~U[2026-06-15 00:00:00Z]

    test "a step over the whole field still parses" do
      assert {:ok, %{kind: "cron"}} = Schedule.parse("*/15 * * * *", now: @midnight)
    end

    test "a range matches the first value inside it" do
      # Mon 2026-06-15 00:00Z; "30 9-17 * * *" first fires at 09:30 UTC.
      {:ok, parsed} = Schedule.parse("30 9-17 * * *", now: @midnight)
      assert parsed.next_run_at == ~U[2026-06-15 09:30:00Z]
    end

    test "a list matches its earliest member" do
      # minutes 5,20,40 of hour 0 — earliest future after 00:00 is 00:05.
      {:ok, parsed} = Schedule.parse("5,20,40 0 * * *", now: @midnight)
      assert parsed.next_run_at == ~U[2026-06-15 00:05:00Z]
    end

    test "a stepped range only matches values on the step" do
      # hours 8-18 step 4 => 8,12,16; minute 0. First future is 08:00 UTC.
      {:ok, parsed} = Schedule.parse("0 8-18/4 * * *", now: @midnight)
      assert parsed.next_run_at == ~U[2026-06-15 08:00:00Z]

      # 10:00 is NOT on the 8/12/16 step, so a 10:xx now skips to 12:00.
      {:ok, later} = Schedule.parse("0 8-18/4 * * *", now: ~U[2026-06-15 10:30:00Z])
      assert later.next_run_at == ~U[2026-06-15 12:00:00Z]
    end

    test "a comma list of ranges and singletons composes" do
      # day-of-month 1,15-17; here at 2026-06-15 it should match the 15th.
      {:ok, parsed} = Schedule.parse("0 0 1,15-17 * *", now: @midnight)
      assert parsed.next_run_at == ~U[2026-06-16 00:00:00Z]
    end

    test "weekday 7 and 0 both mean Sunday" do
      # 2026-06-15 is a Monday; next Sunday 00:00Z is 2026-06-21.
      {:ok, with_seven} = Schedule.parse("0 0 * * 7", now: @midnight)
      {:ok, with_zero} = Schedule.parse("0 0 * * 0", now: @midnight)
      assert with_seven.next_run_at == ~U[2026-06-21 00:00:00Z]
      assert with_zero.next_run_at == with_seven.next_run_at
    end

    test "malformed cron fields are rejected" do
      for expr <- [
            "60 * * * *",
            "1- * * * *",
            "5-1 * * * *",
            "1,, * * * *",
            "1-99 * * * *",
            "*/0 * * * *",
            "abc * * * *",
            "0 0 * * 8"
          ] do
        assert {:error, {:invalid_schedule, ^expr}} = Schedule.parse(expr, now: @midnight),
               "expected #{expr} to be rejected"
      end
    end
  end
end
