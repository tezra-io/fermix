defmodule FermixCore.Coding.FollowTest do
  @moduledoc "The home's standing look at each computer, and at the age of what it holds."
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Home.Follow
  alias FermixCore.Coding.Home.Route
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Computers.Outcome
  alias FermixTestSupport.CodeNotices
  import FermixTestSupport.CodeNotices
  import FermixTestSupport.CodingDriver, only: [request: 3]

  @day 86_400

  test "a result nobody opened leaves the inbox with age, and the open apps hear of it" do
    c = start!()
    p = client(c, :phone, "phone", "paired-key")
    publish(p, 1, task: "orchard")
    publish(p, 2, task: "cellar", kind: "request", subject: "pick")

    registry = :"code_age_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    {:ok, _} = Registry.register(registry, {:index, p.home, p.owner}, :phone)
    later = fn -> System.system_time(:millisecond) + 8 * @day * 1000 end
    opts = Keyword.merge(c.opts, name: nil, registry: registry, clock: later)
    start_supervised!({Follow, opts})

    host = p.executor_id
    assert_receive {:coding_cursor, ^host, cursor} when cursor > 2, 15_000

    assert {:ok, %{"entries" => [], "removed" => ["orchard"], "waiting" => 1, "sessions" => 1}} =
             Service.call(p, request(p, "inbox", %{"after" => 2}))
  end

  @studio "ex_" <> String.duplicate("b2", 16)
  @linked %{
    device_id: "studio",
    name: "Studio Two",
    connected: true,
    offers: [%{id: "coding", state: :on, detail: "2.#{@studio}.1.11"}]
  }

  test "a linked computer is behind until a watch of it brought all it had, and once one fails" do
    c = start!()
    test = self()
    registry = :"code_behind_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})

    invoke = fn _, _, "watch", _, _, _ ->
      send(test, {:watching, self()})

      receive do
        {:said, answer} -> answer
      after
        15_000 -> flunk("the test never answered the watch")
      end
    end

    own = [name: nil, registry: registry, invoke: invoke, computers: fn -> {:ok, [@linked]} end]
    c = %{c | opts: Keyword.merge(c.opts, own)}
    id = %{role: :primary, caller: :independent, owner: "main", client: :desktop, device: "mac"}
    assert {:ok, scope, _} = Service.open(id, c.opts)
    assert {:ok, s} = Route.select(scope, @studio)
    assert {:ok, :pending} = home(c, {:begin_continue, s, "w"})
    assert {:ok, :granted} = home(c, {:grant_device, s, "w"})
    {:ok, _} = Registry.register(registry, {:index, s.home, s.owner}, :desktop)

    start_supervised!({Follow, c.opts})
    assert_receive {:watching, watch}, 10_000
    refute Follow.caught_up?(s)

    # A full answer may leave more behind; the one after it holds the rest. The
    # home knows a change it has, so this one costs the disk a single commit.
    page = List.duplicate(CodeNotices.event(s, 1), 100)

    for events <- [page, []], reduce: watch do
      watch ->
        refute_received {:coding_delayed, _}
        send(watch, {:said, brought(events)})
        if events != [], do: acknowledged()
        assert_receive {:watching, next}, 10_000
        next
    end
    |> then(fn watch ->
      assert_receive {:coding_delayed, @studio}, 10_000
      assert Follow.caught_up?(s)
      send(watch, {:said, {:error, :connection_lost}})
    end)

    assert_receive {:coding_delayed, @studio}, 10_000
    refute Follow.caught_up?(s)
  end

  defp acknowledged do
    assert_receive {:watching, confirm}, 10_000
    send(confirm, {:said, answered(%{"through" => 1})})
  end

  defp brought(events) do
    events = events |> Jason.encode!() |> Jason.decode!()
    answered(%{"events" => events, "signals" => [], "index_rev" => 1})
  end

  defp answered(result),
    do: {:ok, %Outcome{status: :ok, computer: "studio", result: %{"result" => result}}}
end
