defmodule FermixCore.Coding.AlertTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Home.Alert
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Home.Sync
  alias FermixCore.Computers.Computer
  alias FermixCore.Computers.Outcome
  alias FermixCore.Harness.MachineStore
  import FermixTestSupport.CodeNotices
  import FermixTestSupport.CodingDriver, only: [request: 2, request: 3]

  setup do
    c = start!()
    registry = :"notice_registry_#{System.unique_integer([:positive])}"
    active = :"notice_active_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    start_supervised!({Registry, keys: :unique, name: active})
    test = self()

    push = fn d ->
      send(test, {:push, d})
      :accepted
    end

    c = %{
      c
      | opts:
          Keyword.merge(c.opts,
            registry: registry,
            active: active,
            clock: fn -> 100 end,
            push: push
          )
    }

    p = client(c, :phone, "iphone", "binding")
    %{p: p, reg: registry, c: c}
  end

  test "an absent phone gets an immediate content-free alert, even if another desktop is open",
       ctx do
    mac = client(ctx.c, :desktop, "desktop", "local")
    assert :ok = Alert.subscribe(mac)
    publish(ctx.p, 1)
    assert {:ok, deliveries} = delivery(ctx.p, {:claim, 100, 8})
    assert length(deliveries) == 2
    for d <- deliveries, do: assert(:ok == Alert.deliver(d, ctx.c.opts))
    assert_received {:coding_notice, %{notice_id: id, revision: 1}}

    assert_received {:push,
                     %{notice_id: ^id, revision: 1, device: "iphone", attempts: 1} = pushed}

    refute Map.has_key?(pushed, :task_id)
    refute Map.has_key?(pushed, :turn_id)
    refute Map.has_key?(pushed, :executor_id)

    assert {:ok, %{"accepted" => true, "presented" => false, "read_revision" => 0}} =
             Service.call(ctx.p, request(ctx.p, "notice", %{"notice_id" => id}))
  end

  # A linked computer's change, brought and committed as a watch brings it.
  defp brought(s, events) do
    events = for e <- events, do: e |> Jason.encode!() |> Jason.decode!()

    invoke = fn _, _, _, %{"request" => request}, _, _ ->
      answer =
        if through = request["through"],
          do: %{"through" => through},
          else: %{"events" => events, "signals" => [], "index_rev" => 1, "more" => false}

      {:ok, %Outcome{status: :ok, computer: "studio", result: %{"result" => answer}}}
    end

    peer = %{device_id: "studio", connected: true}
    linked = Map.merge(s, %{peer: peer, opts: Keyword.put(s.opts, :invoke, invoke)})
    count = length(events)
    assert {:ok, ^count, 1, false} = Sync.follow(linked, nil)
  end

  test "the alerts of a session some app has open wait five seconds on every device, then come once",
       %{p: p, c: c, reg: reg} do
    mac = client(c, :desktop, "mac", "local")
    :ok = Alert.subscribe(mac)
    {:ok, _} = Registry.register(reg, {:open, p.home, p.owner, p.executor_id, "orchard"}, nil)
    brought(p, [event(p, 1, task: "orchard", at: 200), event(p, 2, task: "barn", at: 100)])

    # The app is told of both at once; what waits is the alert alone.
    inbox = fn s -> elem(Service.call(s, request(s, "inbox")), 1)["entries"] end
    held = [{"orchard", "held"}, {"barn", nil}]
    for s <- [p, mac], do: assert(Enum.map(inbox.(s), &{&1["task_id"], &1["alert"]}) == held)
    assert {:ok, now} = delivery(p, {:claim, 100, 20})
    assert [%{device: "iphone"}, %{device: "mac"}] = Enum.sort_by(now, & &1.device)
    for d <- now, do: assert(:ok = Alert.deliver(d, c.opts))
    [orchard, barn] = Enum.map(inbox.(p), & &1["notice_id"])
    assert_received {:coding_notice, %{notice_id: ^barn}}
    assert_received {:push, %{notice_id: ^barn}}

    assert {:ok, 5_100} = delivery(p, :next)
    later = Keyword.put(c.opts, :clock, fn -> 5_100 end)
    assert {:ok, due} = delivery(p, {:claim, 5_100, 20})
    for d <- due, do: Alert.deliver(d, later)
    assert_received {:coding_notice, %{notice_id: ^orchard}}
    assert_received {:push, %{notice_id: ^orchard}}
    assert {:ok, rest} = delivery(p, {:claim, 900_000, 20})
    for d <- rest, do: Alert.deliver(d, Keyword.put(c.opts, :clock, fn -> 900_000 end))
    refute_received {:coding_notice, _}
    refute_received {:push, _}
  end

  @away %Computer{device_id: "studio", name: "studio", offers: [], executor_id: nil}

  test "an alert of a computer that dropped out waits for it, and one no computer goes by ends",
       %{p: p, c: c} do
    publish(p, 1)
    assert {:ok, [d]} = delivery(p, {:claim, 100, 20})
    linked = &Keyword.put(c.opts, :computers, fn -> {:ok, [struct!(@away, &1)]} end)

    assert :ok = Alert.deliver(%{d | executor_id: "studio"}, linked.(executor_id: "studio"))
    assert {:ok, [d]} = delivery(p, {:claim, 1_000_000, 20})
    assert :ok = Alert.deliver(%{d | executor_id: "studio"}, linked.([]))
    assert {:ok, [_]} = delivery(p, {:claim, 2_000_000, 20})

    publish(p, 2)
    assert {:ok, [d]} = delivery(p, {:claim, 2_000_000, 20})
    assert :ok = Alert.deliver(%{d | executor_id: "studio"}, linked.(executor_id: "another"))
    assert {:ok, again} = delivery(p, {:claim, 3_000_000, 20})
    refute d.notice_id in Enum.map(again, & &1.notice_id)
    refute_received {:push, _}
  end

  test "a silent connected socket gets one push only after its grace settles", %{p: p} do
    :ok = Alert.subscribe(p)
    publish(p, 1)
    assert {:ok, [d]} = delivery(p, {:claim, 100, 8})
    assert :ok = Alert.deliver(d, p.opts)
    assert_received {:coding_notice, %{notice_id: id}}
    refute_received {:push, _}
    assert {:ok, [d]} = delivery(p, {:claim, 5100, 8})
    assert :ok = Alert.deliver(d, Keyword.put(p.opts, :clock, fn -> 5100 end))
    assert_received {:push, %{notice_id: ^id}}
    refute_received {:coding_notice, _}
    assert {:ok, []} = delivery(p, {:claim, 999_999, 8})
  end

  test "a read in another app or an unpaired device wins before transport I/O", %{p: p, c: c} do
    publish(p, 1)
    publish(p, 2)
    assert {:ok, [a, b]} = delivery(p, {:claim, 100, 8})
    mac = client(c, :desktop, "mac", "local")

    seen = %{"through" => 2, "task_id" => "task1"}
    assert {:ok, %{"read" => 1}} = Service.call(mac, request(mac, "read", seen))

    assert :stale = Alert.deliver(a, p.opts)
    :ok = Service.revoke(p.device, p.opts)
    assert :stale = Alert.deliver(b, p.opts)
    refute_received {:push, _}
  end

  test "an expired decision and a login that was restored are withdrawn without an alert", %{p: p} do
    publish(p, 1, kind: "request", subject: "expired")
    publish(p, 2, kind: "login", subject: "login.claude")
    opts = Keyword.put(p.opts, :check, fn "claude", _ -> %{ready: true} end)
    assert {:ok, rows} = delivery(p, {:claim, 100, 8})
    assert length(rows) == 2
    for item <- rows, do: assert(:stale == Alert.deliver(item, opts))
    assert {:ok, %{"entries" => []}} = Service.call(p, request(p, "inbox"))
    refute_received {:push, _}
  end

  test "unavailable alert transport leaves an unread decision, with an explicit delivery reason",
       %{p: p} do
    deadline = %{
      home: p.home,
      owner: p.owner,
      vendor: "codex",
      account_id: "account",
      generation: "profile",
      expires_at: 200,
      checked_at: 100
    }

    assert {:ok, :active} =
             MachineStore.operation({:catalog, {:activate, deadline}}, server: p.store)

    assert {:ok, 1} = Sync.flush(p, server: p.repo)

    opts =
      Keyword.merge(p.opts,
        check: fn _, _ -> flunk("alert delivery must not launch the CLI") end,
        push: fn _ -> :disabled end
      )

    assert {:ok, [d]} = delivery(p, {:claim, 100, 1})
    assert :ok = Alert.deliver(d, opts)

    assert {:ok, %{"entries" => [%{"alert" => "disabled", "kind" => "login"}]}} =
             Service.call(p, request(p, "inbox"))
  end
end
