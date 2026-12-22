defmodule FermixCore.Coding.NoticeDeliveryTest do
  use ExUnit.Case, async: true
  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Schema
  alias FermixCore.Memory.Repo
  alias FermixCore.StoreSql, as: DB
  import FermixTestSupport.CodeNotices
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]

  setup do
    c = start!()
    phone = client(c, :phone, "phone", "paired-key")
    %{c: c, p: phone}
  end

  test "an earlier receipt keyed to its integer cursor migrates to the stable notice id exactly once" do
    {:ok, conn} = Sqlite3.open(":memory:")

    try do
      :ok =
        Sqlite3.execute(
          conn,
          "PRAGMA foreign_keys=ON;" <>
            Schema.home() <> Schema.routing() <> Schema.sharing() <> Schema.recall()
        )

      :ok =
        Sqlite3.execute(conn, """
        INSERT INTO coding_notices VALUES(9,'opaque','main','h','host','task','turn','result','completed',1,0,0,1);
        INSERT INTO coding_notice_delivery(notice_id,revision,device,attempts,accepted_at)
          VALUES('9',1,'phone',2,53);
        """)

      assert :ok = Sqlite3.execute(conn, Schema.notifications())

      assert {:ok, [["opaque", 2, 53]]} =
               DB.query_all(
                 conn,
                 "SELECT notice_id,attempts,accepted_at FROM coding_notice_delivery",
                 []
               )

      assert {:ok, []} = DB.query_all(conn, "PRAGMA foreign_key_check", [])
    after
      :ok = Sqlite3.close(conn)
    end
  end

  test "the projection and device work commit together and survive a lost acknowledgement", %{
    p: p,
    c: c
  } do
    _old = client(c, :phone, "old", nil)
    publish(p, 1)
    publish(p, 2)
    assert {:ok, :duplicate} = home(p, {:change, p.executor_id, event(p, 1)})
    assert {:error, {:change_gap, 3}} = home(p, {:change, p.executor_id, event(p, 4)})
    assert {:ok, [a, b]} = delivery(p, {:claim, 1000, 20})
    assert {a.device, a.turn_id, a.attempts, a.pairing} == {"phone", "turn1", 0, "paired-key"}
    assert b.device == "phone" and b.turn_id == "turn2"
    assert {:ok, []} = delivery(p, {:claim, 1001, 20})
    :ok = stop_supervised(Repo)
    new = %{p | repo: start_supervised!(c.child)}
    assert {:ok, [retry, second]} = delivery(new, {:claim, 100_000, 20})
    assert retry.notice_id == a.notice_id and retry.lease != a.lease
    assert second.notice_id == b.notice_id
    assert {:error, :stale_delivery} = delivery(new, {:attempt, a, 100_001})
    assert {:ok, %{"notices" => rows}} = Service.call(new, request(new, "inbox"))
    assert Enum.map(rows, & &1["turn_id"]) == ["turn1", "turn2"]
  end

  test "a live device has five seconds to present, never an implicit read", %{p: p, c: c} do
    mac = client(c, :desktop, "laptop", "local-user")
    publish(p, 1)
    assert {:ok, deliveries} = delivery(p, {:claim, 1_000, 20})
    assert length(deliveries) == 2
    for d <- deliveries, do: assert({:ok, :recorded} == delivery(p, {:finish, d, :live, 1_000}))
    assert {:ok, []} = delivery(p, {:claim, 5_999, 20})
    [d | _] = deliveries
    attrs = %{"expected_rev" => d.revision, "notice_id" => d.notice_id}
    assert {:ok, %{"presented" => true}} = Service.call(p, request(p, "presented", attrs))

    assert {:ok, %{"notices" => [%{"read_revision" => 0}]}} =
             Service.call(mac, request(mac, "inbox"))

    assert {:ok, []} = delivery(p, {:claim, 6_000, 20})
    assert {:ok, %{"read_revision" => 1}} = Service.call(mac, request(mac, "read", attrs))

    assert {:ok, %{"changes" => [%{"read_revision" => 1}], "cursor" => cursor}} =
             Service.call(p, request(p, "events"))

    assert {:ok, %{"changes" => []}} =
             Service.call(p, request(p, "events", %{"after_seq" => cursor}))
  end

  # The home counts a row's unread notices, so a read moves no row. The
  # changed notice brings the session's new count, the one its row has.
  test "a changed notice carries its session's unread count, the count of its row", %{p: p} do
    publish(p, 1, task: "orchard", turn: "turn1")
    publish(p, 2, task: "orchard", turn: "turn2")
    publish(p, 3, task: "cellar", turn: "turn3")

    assert {:ok, %{"notices" => [first, _, _] = notices}} = Service.call(p, request(p, "inbox"))
    assert Enum.map(notices, & &1["unread_count"]) == [2, 2, 1]
    assert unread(p, "orchard") == 2 and unread(p, "cellar") == 1

    assert {:ok, %{"cursor" => seen}} = Service.call(p, request(p, "events"))
    attrs = %{"expected_rev" => 1, "notice_id" => first["notice_id"]}
    assert {:ok, %{"read_revision" => 1}} = Service.call(p, request(p, "read", attrs))

    assert {:ok, %{"changes" => [%{"task_id" => "orchard", "unread_count" => 1}]}} =
             Service.call(p, request(p, "events", %{"after_seq" => seen}))

    assert unread(p, "orchard") == 1 and unread(p, "cellar") == 1
  end

  test "a withdrawn notice, an unknown one and a cursor past the end each have a word", %{p: p} do
    publish(p, 1, kind: "login", subject: "login.codex")
    assert {:ok, %{"notices" => [login]}} = Service.call(p, request(p, "inbox"))
    assert {:ok, :withdrawn} = home(p, {:delivery, {:withdraw, p, "login.codex"}})
    attrs = %{"expected_rev" => 1, "notice_id" => login["notice_id"]}
    unknown = %{attrs | "notice_id" => String.duplicate("A", 43)}

    answers = [
      Service.call(p, request(p, "read", attrs)),
      Service.call(p, request(p, "read", unknown)),
      Service.call(p, request(p, "events", %{"after_seq" => 900}))
    ]

    codes = for {:error, reason} <- answers, do: Protocol.error("r", reason).code
    assert codes == ["stale_notice", "notice_unavailable", "invalid_cursor"]
  end

  test "deferred authorization checks are bounded separately and never mark a notice read", %{
    p: p
  } do
    publish(p, 1)

    for now <- [1_000, 31_000, 61_000] do
      assert {:ok, [%{attempts: 0} = d]} = delivery(p, {:claim, now, 20})
      assert {:ok, :recorded} = delivery(p, {:finish, d, :deferred, now})
    end

    assert {:ok, []} = delivery(p, {:claim, 500_000, 20})

    assert {:ok, %{"notices" => [%{"read_revision" => 0, "alert" => "exhausted"}]}} =
             Service.call(p, request(p, "inbox"))
  end

  test "record the send before transport, respect hints, survive a lost reply and cap attempts",
       %{p: p} do
    publish(p, 1)
    assert {:ok, [d]} = delivery(p, {:claim, 1_000, 20})
    assert {:ok, :recorded} = delivery(p, {:finish, d, :live, 1_000})
    assert {:ok, [one]} = delivery(p, {:claim, 6_000, 20})
    assert one.live_at == 1_000
    assert {:ok, %{attempts: 1}} = delivery(p, {:attempt, one, 6_000})
    assert {:error, :stale_delivery} = delivery(p, {:attempt, one, 6_001})
    assert {:ok, [two]} = delivery(p, {:claim, 100_000, 20})
    assert two.attempts == 1 and one.notice_id == two.notice_id
    assert {:ok, two} = delivery(p, {:attempt, two, 100_001})
    assert {:ok, :recorded} = delivery(p, {:finish, two, {:retry, 60_000}, 100_003})
    assert {:ok, []} = delivery(p, {:claim, 160_002, 20})
    assert {:ok, [three]} = delivery(p, {:claim, 160_003, 20})
    assert {:ok, %{attempts: 3} = three} = delivery(p, {:attempt, three, 160_003})
    assert {:ok, :recorded} = delivery(p, {:finish, three, {:retry, 0}, 160_004})
    assert {:ok, []} = delivery(p, {:claim, 500_000, 20})

    assert {:ok, %{"notices" => [%{"alert" => "exhausted", "read_revision" => 0}]}} =
             Service.call(p, request(p, "inbox"))
  end

  test "the same identity at a different pairing cannot receive an old notice or rescue an old lease",
       %{c: c, p: p} do
    publish(p, 1)
    assert {:ok, [d]} = delivery(p, {:claim, 1, 20})
    replacement = client(c, :phone, p.device, "different-pair")
    refute Service.permitted?(p)
    assert {:error, :stale_delivery} = delivery(p, {:attempt, d, 2})
    assert {:ok, []} = delivery(p, {:claim, 99_000, 20})
    publish(replacement, 2)
    assert {:ok, [next]} = delivery(p, {:claim, 100_000, 20})
    assert next.turn_id == "turn2" and next.pairing == "different-pair"
    assert :ok = Service.revoke(replacement.device, replacement.opts)
    assert {:error, :stale_delivery} = delivery(p, {:attempt, next, 100_001})
  end

  test "a verified correction advances the same stable notice beyond a late owner read", %{p: p} do
    publish(p, 1, outcome: "unknown")

    assert {:ok, %{"changes" => [first], "cursor" => before}} =
             Service.call(p, request(p, "events"))

    attrs = %{"expected_rev" => 1, "notice_id" => first["notice_id"]}
    assert {:ok, %{"read_revision" => 1}} = Service.call(p, request(p, "read", attrs))
    publish(p, 2, task: "task1", turn: "turn1", rev: 3, outcome: "failed")
    assert {:error, {:stale_revision, 3}} = Service.call(p, request(p, "read", attrs))

    assert {:ok, %{"changes" => [corrected]}} =
             Service.call(p, request(p, "events", %{"after_seq" => before}))

    assert corrected["notice_id"] == first["notice_id"]
    assert corrected["kind"] == "failed" and corrected["read_revision"] == 1
    assert {:ok, [d]} = delivery(p, {:claim, 100, 20})
    assert d.revision == 3
  end

  test "a delayed sign-in check cannot withdraw the next incident on the same account", %{p: p} do
    publish(p, 1, kind: "login", subject: "login.codex")
    assert {:ok, [old]} = delivery(p, {:claim, 1, 1})
    publish(p, 2, kind: "login", subject: "login.codex")
    assert {:ok, :withdrawn} = delivery(p, {:withdraw_exact, p, old})
    assert {:ok, [current]} = delivery(p, {:claim, 2, 1})
    refute current.notice_id == old.notice_id
    assert current.kind == "login"
  end

  test "checking a verified profile withdraws an expired sign-in without changing a result", %{
    p: p
  } do
    publish(p, 1, outcome: "failed")
    publish(p, 2, task: "task1", turn: "turn1", kind: "login", subject: "login.claude")
    assert {:ok, 2} = delivery(p, {:unread, p})
    assert {:ok, :withdrawn} = delivery(p, {:withdraw, p, "login.claude"})
    assert {:ok, 1} = delivery(p, {:unread, p})
    assert {:ok, [d]} = delivery(p, {:claim, 1, 20})
    assert d.kind == "failed"
  end

  test "a resolution withdraws the live card across pages and cancels an outstanding delivery", %{
    p: p
  } do
    publish(p, 1, kind: "request", subject: "choice")
    publish(p, 2)

    assert {:ok, %{"changes" => [card], "cursor" => cursor, "through_seq" => high}} =
             Service.call(p, request(p, "events", %{"limit" => 1}))

    assert card["subject"] == "choice" and cursor < high
    assert {:ok, [question]} = delivery(p, {:claim, 1, 1})
    publish(p, 3, kind: "resolved", subject: "choice", turn: "turn1", task: "task1", rev: 2)
    assert {:error, :stale_delivery} = delivery(p, {:attempt, question, 2})

    assert {:ok, %{"changes" => [finished]}} =
             Service.call(
               p,
               request(p, "events", %{"after_seq" => cursor, "through_seq" => high})
             )

    assert finished["turn_id"] == "turn2"

    assert {:ok, %{"changes" => [withdrawn]}} =
             Service.call(p, request(p, "events", %{"after_seq" => high}))

    assert withdrawn["notice_id"] == card["notice_id"] and withdrawn["withdrawn"]
    assert {:ok, %{"notices" => [_]}} = Service.call(p, request(p, "inbox"))
  end

  defp unread(s, task) do
    assert {:ok, %{^task => row}} = home(s, {:row_info, s, [[task, nil]]})
    row.unread_count
  end
end
