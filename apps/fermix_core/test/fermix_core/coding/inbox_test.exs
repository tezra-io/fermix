defmodule FermixCore.Coding.InboxTest do
  @moduledoc "\"Since you left\" as the home keeps and answers it: one entry a session."
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Home.Service
  alias FermixCore.StoreSql, as: DB
  alias FermixTestSupport.TelemetryCapture
  import FermixTestSupport.CodeNotices
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]

  @hour 3_600
  @day 24 * @hour

  setup do
    c = start!()
    %{c: c, p: client(c, :phone, "phone", "paired-key")}
  end

  test "a session is one entry, newest first, with its own unseen results", %{p: p} do
    publish(p, 1, task: "orchard", turn: "t1", at: 100, agent: "claude")
    publish(p, 2, task: "cellar", turn: "t2", at: 300, outcome: "interrupted")
    publish(p, 3, task: "orchard", turn: "t3", at: 200, agent: "claude", outcome: "failed")

    assert {:ok, page} = Service.call(p, request(p, "inbox"))
    assert %{"sessions" => 2, "waiting" => 0, "next_before" => nil, "delayed" => false} = page
    assert page["notice_cursor"] == 3
    assert [cellar, orchard] = page["entries"]

    assert %{"task_id" => "cellar", "status" => "stopped", "at" => 300, "unread" => 1} = cellar

    assert %{
             "task_id" => "orchard",
             "agent" => "claude",
             "kind" => "result",
             "status" => "failed",
             "at" => 200,
             "unread" => 2,
             "turn_id" => "t3",
             "subject" => "result",
             "presented" => false,
             "alert" => nil
           } = orchard

    assert orchard["executor_id"] == p.executor_id
    assert unread(p, "orchard") == 2 and unread(p, "cellar") == 1
  end

  test "a question shows before a sign-in and both before a result, each with its own time", %{
    p: p
  } do
    publish(p, 1, task: "orchard", turn: "t1", at: 500)
    publish(p, 2, task: "orchard", turn: "t2", at: 100, kind: "request", subject: "pick")

    publish(p, 3,
      task: "orchard",
      turn: "t3",
      at: 200,
      kind: "login",
      subject: "login.codex"
    )

    assert %{kind: "request", status: "needs_input", at: 100, unread: 1, subject: "pick"} =
             only(p)

    assert {:ok, %{sessions: 1, waiting: 1}} = inbox(p)
    publish(p, 4, task: "orchard", turn: "t2", kind: "resolved", subject: "pick", rev: 2)
    assert %{kind: "login", status: "needs_input", at: 200, unread: 1} = only(p)
    assert {:ok, %{waiting: 1}} = inbox(p)
    publish(p, 5, task: "orchard", turn: "t3", kind: "login_cleared", subject: "login.codex")
    assert %{kind: "result", status: "completed", at: 500, unread: 1} = only(p)
    assert {:ok, %{sessions: 1, waiting: 0}} = inbox(p)
  end

  test "older pages go on from a place in the order while entries change above it", %{p: p} do
    for {at, n} <- Enum.with_index([100, 900, 100, 100, 500], 1),
        do: publish(p, n, task: "s#{n}", turn: "t#{n}", at: at)

    assert {:ok, %{entries: first, next_before: place, sessions: 5}} = inbox(p, nil, 2)
    assert Enum.map(first, & &1.task_id) == ["s2", "s5"]
    assert is_binary(place)

    # One newer session, and the last entry of the page is read meanwhile.
    publish(p, 6, task: "s6", turn: "t6", at: 950)
    assert {:ok, [_]} = home(p, {:read, p, 6, "s5"})

    assert {:ok, %{entries: second, next_before: place}} = inbox(p, place, 2)
    assert Enum.map(second, & &1.task_id) == ["s4", "s3"]
    assert {:ok, %{entries: [%{task_id: "s1"}], next_before: nil}} = inbox(p, place, 2)

    forged = Base.url_encode64("9999999999999999999999.1", padding: false)
    for bad <- ["AA", forged], do: assert({:error, :invalid_cursor} == inbox(p, bad, 2))
  end

  test "a read marks results up to its place and never a question or a later one", %{p: p} do
    publish(p, 1, task: "orchard", turn: "t1")
    publish(p, 2, task: "cellar", turn: "t2")
    publish(p, 3, task: "barn", turn: "t3", kind: "request", subject: "pick")
    publish(p, 4, task: "orchard", turn: "t4", at: 900)

    assert {:ok, %{"through" => 3, "read" => 1}} =
             Service.call(p, request(p, "read", %{"through" => 3, "task_id" => "orchard"}))

    assert {:ok, %{entries: entries}} = inbox(p)

    assert Enum.map(entries, &{&1.task_id, &1.unread}) |> Enum.sort() ==
             [{"barn", 0}, {"cellar", 1}, {"orchard", 1}]

    # The same read again finds nothing, and says so.
    assert {:ok, %{"read" => 0}} =
             Service.call(p, request(p, "read", %{"through" => 3, "task_id" => "orchard"}))

    assert {:ok, %{notice_cursor: cursor}} = inbox(p)

    TelemetryCapture.attach([[:fermix, :code, :notice]], executor_id: p.executor_id)

    assert {:ok, %{"read" => 2}} =
             Service.call(p, request(p, "read", %{"through" => cursor}))

    for _ <- 1..2, do: assert_receive({:telemetry, _, _, %{phase: :read, revision: 1}})
    refute_received {:telemetry, _, _, _}

    assert %{task_id: "barn", kind: "request"} = only(p)
    assert unread(p, "orchard") == 0

    assert {:ok, %{notice_cursor: last}} = inbox(p)

    assert {:error, :invalid_cursor} =
             Service.call(p, request(p, "read", %{"through" => last + 1}))
  end

  test "a corrected result comes back unseen at its turn's own time", %{p: p} do
    publish(p, 1, task: "orchard", turn: "t1", at: 100, outcome: "unknown")
    %{notice_id: id} = only(p)
    assert {:ok, %{notice_cursor: before}} = inbox(p)
    assert {:ok, [_]} = home(p, {:read, p, before, nil})

    publish(p, 2, task: "orchard", turn: "t1", at: 900, rev: 3, outcome: "failed")
    assert %{notice_id: ^id, status: "failed", at: 100, revision: 3} = only(p)

    # A read of what the app had seen does not reach the correction.
    assert {:ok, []} = home(p, {:read, p, before + 1, nil})
  end

  test "a computer whose clock runs ahead leads no list", %{p: p} do
    before = now()
    publish(p, 1, task: "cellar", turn: "t1", at: before + 9_000)
    assert %{at: at} = only(p)
    assert at in before..now()
  end

  test "changes name each changed session once, and each that holds nothing", %{p: p} do
    publish(p, 1, task: "orchard", turn: "t1")
    publish(p, 2, task: "cellar", turn: "t2")
    assert {:ok, %{notice_cursor: 2}} = inbox(p)

    publish(p, 3, task: "orchard", turn: "t3")
    assert {:ok, [_]} = home(p, {:read, p, 3, "cellar"})
    publish(p, 4, task: "barn", turn: "t4")
    publish(p, 5, task: "barn", kind: "forgotten")

    assert {:ok, view} = Service.call(p, request(p, "inbox", %{"after" => 2}))
    assert %{"from_cursor" => 2, "sessions" => 1, "waiting" => 0, "delayed" => false} = view
    assert [%{"task_id" => "orchard", "unread" => 2}] = view["entries"]
    assert Enum.sort(view["removed"]) == ["barn", "cellar"]
    refute Map.has_key?(view, "next_before")

    assert {:ok, %{"entries" => [], "removed" => []}} =
             Service.call(p, request(p, "inbox", %{"after" => view["notice_cursor"]}))
  end

  test "a place the inbox cannot follow is answered with reload, never with a gap", %{p: p} do
    for n <- 1..3, do: publish(p, n, task: "s#{n}")
    assert {:ok, :reload} = changes(p, 1, 1)
    assert {:ok, %{entries: [_, _]}} = changes(p, 1, 2)

    assert {:ok, %{"reload" => true, "delayed" => false} = again} =
             Service.call(p, request(p, "inbox", %{"after" => 900}))

    assert map_size(again) == 2

    # Read and deleted while the app was away: what it holds cannot be mended.
    assert {:ok, [_]} = home(p, {:read, p, 3, "s2"})
    assert {:ok, %{removed: ["s2"], notice_cursor: after_read}} = changes(p, 3, 50)
    assert {:ok, []} = home(p, {:sweep, now() + 7 * @day - @hour})
    assert {:ok, %{removed: ["s2"]}} = changes(p, 3, 50)
    assert {:ok, [_]} = home(p, {:sweep, now() + 15 * @day})
    assert {:ok, :reload} = changes(p, 3, 50)
    # The two results the same step withdrew are news to an app from here on.
    assert {:ok, %{removed: removed, sessions: 0}} = changes(p, after_read, 50)
    assert Enum.sort(removed) == ["s1", "s3"]
  end

  test "an unseen result leaves after a week, what is settled goes two weeks on, a question stays",
       ctx do
    %{c: c, p: p} = ctx
    # What counts is when the home recorded it, not when the turn ended.
    publish(p, 1, task: "orchard", turn: "t1", at: 100)
    publish(p, 2, task: "barn", turn: "t2", at: 100, kind: "request", subject: "pick")
    publish(p, 3, task: "cellar", turn: "t3", at: 100)
    assert {:ok, [_]} = home(p, {:read, p, 3, "cellar"})
    assert {:ok, []} = home(p, {:sweep, now() + 7 * @day - @hour})
    assert {:ok, %{sessions: 2}} = inbox(p)

    %{notice_id: id} = Enum.find(elem(inbox(p), 1).entries, &(&1.task_id == "orchard"))
    TelemetryCapture.attach([[:fermix, :code, :notice]], executor_id: p.executor_id)
    late = now() + 7 * @day + @hour
    assert {:ok, [aged]} = home(p, {:sweep, late})
    assert_receive {:telemetry, _, _, %{phase: :expired, notice_id: ^id, revision: 1}}
    assert aged == Map.take(p, [:home, :owner, :executor_id])
    assert %{task_id: "barn"} = only(p)
    assert rows(c) == {3, 3, 3}

    # An alert tapped late still finds its session: two weeks from the read,
    # and for the one nobody opened two weeks from the day it left.
    assert {:ok, []} = home(p, {:sweep, now() + 14 * @day - @hour})
    assert rows(c) == {3, 3, 3}
    assert {:ok, []} = home(p, {:sweep, now() + 14 * @day + @hour})
    assert rows(c) == {2, 2, 2}
    assert {:ok, []} = home(p, {:sweep, late + 14 * @day - @hour})
    assert rows(c) == {2, 2, 2}
    assert {:ok, []} = home(p, {:sweep, late + 14 * @day + @hour})
    assert rows(c) == {1, 1, 1}
    assert %{task_id: "barn", kind: "request"} = only(p)
  end

  # What an index cannot serve fails: no read of the inbox falls back to
  # walking every result the owner has read.
  test "nothing an inbox answers walks the history", %{c: c, p: p} do
    publish(p, 1, task: "orchard")
    notice = only(p).notice_id
    :ok = opened(c.path, &Sqlite3.execute(&1, "DROP INDEX coding_notices_by_age"))
    assert {:error, deleting} = home(p, {:sweep, now()})
    assert inspect(deleting) =~ "coding_notices_by_age"
    :ok = opened(c.path, &Sqlite3.execute(&1, "DROP INDEX coding_unseen"))

    reads = [
      {:inbox, p, nil, 50},
      {:inbox_changes, p, 0, 50},
      {:read, p, 1, nil},
      {:row_info, p, [["orchard", nil]]},
      {:notice, p, notice},
      {:delivery, {:withdraw, p, "login.codex"}},
      {:sweep, now()}
    ]

    for op <- reads do
      assert {:error, reason} = home(p, op)
      assert inspect(reason) =~ "coding_unseen"
    end
  end

  test "the alerts of an open session wait, and only then say so", %{c: c, p: p} do
    mac = client(c, :desktop, "laptop", "local-user")
    publish(p, 1, task: "orchard", held: 1_000)
    assert %{alert: "held", presented: false} = only(p)
    assert %{alert: "held"} = only(mac)
    assert {:ok, 6_000} = delivery(p, :next)
    assert {:ok, []} = delivery(p, {:claim, 5_999, 20})

    # The desktop that posted its own card is done; the phone still waits.
    attrs = %{"expected_rev" => 1, "notice_id" => only(mac).notice_id}
    assert {:ok, %{"presented" => true}} = Service.call(mac, request(mac, "presented", attrs))
    assert %{alert: nil, presented: true} = only(mac)
    assert %{alert: "held", presented: false} = only(p)

    # The wait is the home's own, and outlives its engine.
    :ok = stop_supervised(FermixCore.Memory.Repo)
    p = %{p | repo: start_supervised!(c.child)}
    assert {:ok, [%{device: "phone"} = due]} = delivery(p, {:claim, 6_000, 20})
    assert %{alert: nil} = only(p)
    assert {:ok, :recorded} = delivery(p, {:finish, due, :live, 6_000})
  end

  test "a read, an answer and a withdrawal each end what waits", %{p: p} do
    publish(p, 1, task: "orchard", held: 1_000)
    publish(p, 2, task: "barn", turn: "t2", kind: "request", subject: "pick", held: 1_000)
    publish(p, 3, task: "cellar", turn: "t3", held: 1_000)
    assert {:ok, %{entries: [_, _, _] = held}} = inbox(p)
    assert Enum.all?(held, &(&1.alert == "held"))
    assert {:ok, [_]} = home(p, {:read, p, 3, "orchard"})
    publish(p, 4, task: "barn", turn: "t2", kind: "resolved", subject: "pick", rev: 2)
    publish(p, 5, task: "cellar", kind: "forgotten")
    assert {:ok, []} = delivery(p, {:claim, 900_000, 20})
    assert {:ok, nil} = delivery(p, :next)

    for %{notice_id: id} <- held,
        do: assert({:ok, %{alert: nil}} = home(p, {:notice, p, id}))
  end

  # -- the store, read as the test's own --------------------------------------

  defp now, do: System.system_time(:second)
  defp inbox(s, before \\ nil, limit \\ 50), do: home(s, {:inbox, s, before, limit})
  defp changes(s, from, limit), do: home(s, {:inbox_changes, s, from, limit})

  defp only(s) do
    assert {:ok, %{entries: [entry]}} = inbox(s)
    entry
  end

  defp unread(s, task) do
    assert {:ok, %{^task => row}} = home(s, {:row_info, s, [[task, nil]]})
    row.unread_count
  end

  defp opened(path, fun) do
    {:ok, conn} = Sqlite3.open(path)

    try do
      fun.(conn)
    after
      :ok = Sqlite3.close(conn)
    end
  end

  defp rows(c) do
    sql = """
    SELECT (SELECT COUNT(*) FROM coding_notices),(SELECT COUNT(*) FROM coding_notice_heads),
      (SELECT COUNT(*) FROM coding_notice_delivery)
    """

    {:ok, [counts]} = opened(c.path, &DB.query_all(&1, sql, []))
    List.to_tuple(counts)
  end
end
