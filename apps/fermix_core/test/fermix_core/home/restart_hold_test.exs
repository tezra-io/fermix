defmodule FermixCore.Home.RestartHoldTest do
  # M97 §3.4: a server's restart after an update waits for a move, and for
  # work in progress on a computer and a backup being made, at most ten minutes
  # from the oldest one's start. The clock is handed in.
  use ExUnit.Case, async: true

  alias FermixCore.Home.RestartHold
  alias FermixCore.Management.Copy

  @now ~U[2031-05-04 12:00:00Z]

  defp started(seconds_ago), do: %{started_at: DateTime.add(@now, -seconds_ago, :second)}
  defp backup(seconds_ago), do: Map.put(started(seconds_ago), :kind, :backup)

  test "active local coding never borrows the ten minute computer work deadline" do
    assert %{reason: :coding_work, count: 2, wait_s: 600} =
             hold = RestartHold.view(nil, [started(100_000)], @now, 2)

    assert %{"reason" => "computer_work", "wait_s" => 600} = RestartHold.to_map(hold)
    assert %{reason: :move} = RestartHold.view("streaming", [], @now, 2)
    assert RestartHold.view(nil, [], @now, 0) == nil
  end

  test "an unavailable ledger blocks automatic restart without inventing a writer" do
    assert %{reason: :coding_work, count: 0, wait_s: 600} =
             RestartHold.view(nil, [], @now, :unknown)
  end

  test "nothing running and no move holds nothing" do
    assert RestartHold.view(nil, [], @now) == nil
    assert RestartHold.view("committed", [], @now) == nil
    assert RestartHold.to_map(nil) == nil
  end

  test "a pending move holds the restart for as long as it runs" do
    for phase <- ~w(requested streaming committing aborting enrolling receiving staged activating) do
      assert %{reason: :move, count: 0, wait_s: 600} =
               RestartHold.view(phase, [started(900)], @now)
    end
  end

  test "work in progress holds it until ten minutes after the oldest started" do
    assert %{reason: :computer_work, count: 1, wait_s: 600} =
             RestartHold.view(nil, [started(0)], @now)

    assert %{count: 2, wait_s: 120} = RestartHold.view(nil, [started(30), started(480)], @now)
    assert %{wait_s: 1} = RestartHold.view(nil, [started(599)], @now)
    assert %{wait_s: 0} = RestartHold.view(nil, [started(600)], @now)
    assert %{wait_s: 0, count: 1} = RestartHold.view("done", [started(4_000)], @now)
  end

  test "a start in the future waits the whole bound, never more" do
    assert %{wait_s: 600} = RestartHold.view(nil, [started(-90)], @now)
  end

  test "a backup being made holds it until ten minutes after it started" do
    assert %{reason: :backup, count: 1, wait_s: 600} = RestartHold.view(nil, [backup(0)], @now)
    assert %{reason: :backup, wait_s: 1} = RestartHold.view(nil, [backup(599)], @now)
    assert %{reason: :backup, wait_s: 0} = RestartHold.view(nil, [backup(600)], @now)
    assert %{reason: :backup, wait_s: 0} = RestartHold.view(nil, [backup(4_000)], @now)
  end

  # One total: the oldest start counts, whichever of the two it is.
  test "a backup and a computer's work share the ten minutes" do
    for work <- [[backup(480), started(30)], [started(480), backup(30)]] do
      assert %{reason: :computer_work, count: 2, wait_s: 120} = RestartHold.view(nil, work, @now)
    end
  end

  test "a move and local coding hold it before a backup does" do
    assert %{reason: :move} = RestartHold.view("streaming", [backup(10)], @now)
    assert %{reason: :coding_work, wait_s: 600} = RestartHold.view(nil, [backup(900)], @now, 1)
  end

  # The released schema and the apps' decoders know two reasons, so a backup
  # goes out under `computer_work`, told apart by its sentence. An app shows
  # the sentence whenever a backup runs, with or without an update to come, so
  # it says what a restart after an update does, never that one is coming.
  test "home.status answers a backup under the reason the released apps read" do
    assert RestartHold.to_map(RestartHold.view(nil, [backup(60)], @now)) == %{
             "reason" => "computer_work",
             "count" => 1,
             "wait_s" => 540,
             "sentence" =>
               "Fermix on your server is making a backup. A restart after an update waits " <>
                 "until it is stored, ten minutes at most."
           }

    assert %{"reason" => "computer_work", "count" => 2, "sentence" => both} =
             RestartHold.to_map(RestartHold.view(nil, [backup(60), started(10)], @now))

    assert both ==
             "Fermix on your server is making a backup and running work on a computer. " <>
               "A restart after an update waits until both are done, ten minutes at most."

    assert both in RestartHold.sentences()
  end

  test "home.status answers it with string keys, and its words follow the copy rules" do
    hold = RestartHold.view(nil, [started(60), started(10)], @now)

    assert RestartHold.to_map(hold) == %{
             "reason" => "computer_work",
             "count" => 2,
             "wait_s" => 540,
             "sentence" =>
               "Fermix on your server restarts once the work it runs on your computers ends, " <>
                 "or in ten minutes at most."
           }

    for sentence <- RestartHold.sentences() do
      assert Copy.violations(sentence, :prose) == [], sentence
    end
  end

  test "work in progress must say when it started" do
    assert_raise ArgumentError, ~r/started_at/, fn ->
      RestartHold.view(nil, [%{kind: :command}], @now)
    end
  end
end
