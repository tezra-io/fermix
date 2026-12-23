defmodule FermixChannels.Companion.CodeDispatcherTest do
  use ExUnit.Case, async: true
  alias FermixChannels.Companion.CodeDispatcher
  alias FermixCore.Coding.Home.Alert
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Home.Sync
  alias FermixTestSupport.TelemetryCapture
  import FermixTestSupport.CodeNotices
  import FermixTestSupport.CodingDriver, only: [request: 3]

  setup do
    c = start!()
    registry = :"outbox_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    now = start_supervised!({Agent, fn -> 1_000 end})
    target = self()

    push = fn notification ->
      send(target, {:alert, notification, self()})

      receive do
        {:transport, answer} -> answer
      after
        10_000 -> exit(:stalled)
      end
    end

    opts =
      Keyword.merge(c.opts,
        name: nil,
        registry: registry,
        push: push,
        clock: fn -> Agent.get(now, & &1) end
      )

    c = %{c | opts: opts}
    p = client(c, :phone, "phone-a", "opaque-binding")
    %{p: p, c: c, opts: opts, now: now}
  end

  test "startup drains every due result on its own phone and a stalled sender never blocks another",
       ctx do
    %{p: p, c: c, opts: opts} = ctx
    _ = client(c, :phone, "phone-b", "extra-binding")
    _ = client(c, :phone, "unqualified", nil)
    publish(p, 1)
    publish(p, 2)

    TelemetryCapture.attach([[:fermix, :code, :notice]],
      phase: :accepted,
      executor_id: p.executor_id
    )

    start_supervised!({CodeDispatcher, opts})

    deliveries =
      for _ <- 1..4 do
        assert_receive {:alert, d, pid}, 10_000
        {d, pid}
      end

    assert Enum.sort(Enum.map(deliveries, &elem(&1, 0).device)) ==
             ~w(phone-a phone-a phone-b phone-b)

    assert length(Enum.uniq_by(deliveries, &elem(&1, 0).notice_id)) == 2
    [{_, slow} | fast] = deliveries
    for {_, pid} <- fast, do: send(pid, {:transport, :accepted})

    for _ <- 1..3 do
      assert_receive {:telemetry, [:fermix, :code, :notice], _,
                      %{phase: :accepted, notice_id: id} = event}

      assert Enum.any?(fast, &(elem(&1, 0).notice_id == id))
      refute inspect(event) =~ "binding"
      refute inspect(event) =~ "phone-a"
    end

    send(slow, {:transport, :accepted})
    assert_receive {:telemetry, [:fermix, :code, :notice], _, %{phase: :accepted}}
    assert {:ok, nil} = delivery(p, :next)
    refute_received {:alert, _, _}
    assert {:ok, %{sessions: 2}} = home(p, {:inbox, p, nil, 50})
  end

  test "the same primary resumes a missed presentation on the due tick and honors a read before retry",
       ctx do
    %{p: p, opts: opts, now: now} = ctx
    :ok = Alert.subscribe(p)
    publish(p, 1)
    TelemetryCapture.attach([[:fermix, :code, :notice]], phase: :live, executor_id: p.executor_id)
    dispatcher = start_supervised!({CodeDispatcher, opts})
    assert_receive {:coding_notice, %{notice_id: id}}
    assert_receive {:telemetry, _, _, %{notice_id: ^id, phase: :live}}
    assert {:ok, 6_000} = delivery(p, :next)

    assert {:ok, _} =
             Service.call(p, request(p, "presented", %{"notice_id" => id, "expected_rev" => 1}))

    assert {:ok, nil} = delivery(p, :next)
    publish(p, 2)
    :ok = Sync.committed(p)
    assert_receive {:coding_notice, %{notice_id: second}}
    assert_receive {:telemetry, _, _, %{notice_id: ^second, phase: :live}}
    Agent.update(now, fn _ -> 6_000 end)
    send(dispatcher, :drain)
    assert_receive {:alert, %{notice_id: ^second, attempts: 1}, worker}

    assert {:ok, %{"read" => 1}} =
             Service.call(p, request(p, "read", %{"through" => 2, "task_id" => "task2"}))

    send(worker, {:transport, {:retry, 5000}})
    assert {:ok, nil} = delivery(p, :next)
    assert {:ok, %{entries: [%{task_id: "task1"}]}} = home(p, {:inbox, p, nil, 50})
    refute_received {:alert, _, _}
  end
end
