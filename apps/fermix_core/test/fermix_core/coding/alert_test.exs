defmodule FermixCore.Coding.AlertTest do
  use ExUnit.Case, async: true
  alias FermixCore.Coding.Home.Alert
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Home.Sync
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

    assert {:ok,
            %{"notices" => [%{"accepted" => true, "presented" => false, "read_revision" => 0}]}} =
             Service.call(ctx.p, request(ctx.p, "inbox"))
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

    assert {:ok, _} =
             Service.call(
               mac,
               request(mac, "read", %{"expected_rev" => 1, "notice_id" => a.notice_id})
             )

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
    assert {:ok, %{"notices" => []}} = Service.call(p, request(p, "inbox"))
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

    assert {:ok,
            %{"notices" => [%{"alert" => "disabled", "kind" => "login", "read_revision" => 0}]}} =
             Service.call(p, request(p, "inbox"))
  end
end
