defmodule FermixCore.Computers.RegistryTest do
  # M97 §3.2: what the home knows live of each connected computer.
  use ExUnit.Case, async: true

  alias FermixCore.Computers.Registry
  alias FermixCore.Computers.Store
  alias FermixTestSupport.SafeRm

  @studio "6f1e2d3c-4b5a-4968-8778-695a4b3c2d1e"
  @since ~U[2031-06-01 09:00:00Z]
  @ended ~U[2031-06-01 11:30:00Z]
  @offers [%{id: "files", state: :on, sentence: nil, detail: nil}]

  setup do
    home = SafeRm.make_tmp_dir!("computer_registry")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    name = :"computers_registry_#{System.unique_integer([:positive])}"
    test = self()

    start_supervised!(
      {Registry,
       name: name,
       home: home,
       clock: fn -> @ended end,
       status_changed: fn -> send(test, :computers_changed) && :ok end,
       coding_offered: fn ->
         send(test, {:coding_offered, Registry.live(name)[@studio]}) && :ok
       end,
       targets_changed: fn ->
         send(test, {:targets_changed, Registry.live(name)[@studio]}) && :ok
       end,
       places_offered: fn device_id -> send(test, {:places_offered, device_id}) && :ok end,
       announce: fn registry -> send(test, {:announce, registry}) && :ok end}
    )

    assert_receive {:announce, ^name}
    %{home: home, name: name}
  end

  defp session do
    pid = spawn(fn -> receive do: (:stop -> :ok) end)
    on_exit(fn -> send(pid, :stop) end)
    pid
  end

  # Casts are in order: a call after them reads their effect.
  defp settled(name), do: :sys.get_state(name)

  test "a session starts offering nothing, then what it sent", %{name: name, home: home} do
    session = session()
    :ok = Registry.connected(name, @studio, %{since: @since, session: session, standing: :behind})
    settled(name)

    # It stands where its session's hello put it, for as long as it is up.
    assert %{@studio => %{offers: [], path: nil, since: @since, standing: :behind}} =
             Registry.live(name)

    assert_receive :computers_changed

    :ok = Registry.offers(name, @studio, session, @offers, "0123456789abcdef")
    :ok = Registry.path(name, @studio, session, :relay)
    settled(name)

    assert %{@studio => %{offers: @offers, offers_rev: "0123456789abcdef", path: :relay}} =
             Registry.live(name)

    assert {:ok, %{@studio => %{offers: @offers}}} = Store.read_all(home)
  end

  test "a refused payload is nothing offered, kept as such", %{name: name, home: home} do
    session = session()

    :ok =
      Registry.connected(name, @studio, %{since: @since, session: session, standing: :current})

    :ok = Registry.offers(name, @studio, session, @offers, "0123456789abcdef")
    :ok = Registry.offers(name, @studio, session, [], nil)
    settled(name)

    assert %{@studio => %{offers: []}} = Registry.live(name)
    assert {:ok, %{@studio => %{offers: [], offers_rev: nil}}} = Store.read_all(home)
  end

  test "only a current Code offer wakes recovery and the offer is already readable", %{name: name} do
    current = session()
    detail = "2.ex_" <> String.duplicate("a", 32) <> ".17.00"
    on = [%{id: "coding", state: :on, sentence: nil, detail: detail}]
    off = [%{id: "coding", state: :off, sentence: "Access is off.", detail: nil}]

    :ok =
      Registry.connected(name, @studio, %{since: @since, session: current, standing: :current})

    :ok = Registry.offers(name, @studio, current, @offers, "0123456789abcdef")
    :ok = Registry.offers(name, @studio, current, off, "1123456789abcdef")
    :ok = Registry.offers(name, @studio, session(), on, "2123456789abcdef")
    :ok = Registry.offers(name, @studio, current, [], nil)
    settled(name)
    refute_received {:coding_offered, _}

    :ok = Registry.offers(name, @studio, current, on, "3123456789abcdef")
    settled(name)

    assert_received {:coding_offered,
                     %{session: ^current, offers: ^on, offers_rev: "3123456789abcdef"}}

    refute_received {:coding_offered, _}
  end

  test "a computer's executor outlasts the offer that named it", %{name: name, home: home} do
    session = session()
    code = "ex_" <> String.duplicate("a", 32)
    on = [%{id: "coding", state: :on, sentence: nil, detail: "2.#{code}.17.00"}]
    off = [%{id: "coding", state: :off, sentence: "Access is off.", detail: nil}]
    here = %{since: @since, session: session, standing: :current}
    :ok = Registry.connected(name, @studio, here)

    for {offers, rev} <- [{on, "0123456789abcdef"}, {off, "1123456789abcdef"}, {[], nil}] do
      :ok = Registry.offers(name, @studio, session, offers, rev)
      settled(name)

      assert {:ok, %{@studio => %{offers: ^offers, executor_id: ^code}}} = Store.read_all(home)
    end
  end

  test "the Code apps are told once a computer has said what it offers, and once it is gone",
       %{name: name} do
    session = session()
    here = %{since: @since, session: session, standing: :current}
    :ok = Registry.connected(name, @studio, here)
    :ok = Registry.path(name, @studio, session, :relay)
    settled(name)
    refute_received {:targets_changed, _}

    :ok = Registry.offers(name, @studio, session, @offers, "0123456789abcdef")
    settled(name)
    assert_received {:targets_changed, %{offers: @offers}}
    :ok = Registry.disconnected(name, @studio, session)
    settled(name)
    assert_received {:targets_changed, nil}

    # One too old to be served offers nothing more, so its hello is the news.
    old = session()
    :ok = Registry.connected(name, @studio, %{here | session: old, standing: :settings_only})
    settled(name)
    assert_received {:targets_changed, %{standing: :settings_only}}
    refute_received {:targets_changed, _}
  end

  # M89 D13 B: a computer saying it offers Apple Maps is what wakes the trip
  # placer, so stops that waited for a Mac are placed once one is online.
  test "offers that list places on tell the trip placer which computer; others do not",
       %{name: name} do
    session = session()

    :ok =
      Registry.connected(name, @studio, %{since: @since, session: session, standing: :current})

    :ok = Registry.offers(name, @studio, session, @offers, "0123456789abcdef")
    settled(name)
    refute_received {:places_offered, _device_id}

    off = [%{id: "places", state: :off, sentence: nil, detail: nil}]
    :ok = Registry.offers(name, @studio, session, off, "1123456789abcdef")
    settled(name)
    refute_received {:places_offered, _device_id}

    on = [%{id: "places", state: :on, sentence: nil, detail: nil} | @offers]
    :ok = Registry.offers(name, @studio, session, on, "2123456789abcdef")
    settled(name)
    assert_received {:places_offered, @studio}

    # A word from a session that is no longer the computer's tells nothing.
    :ok = Registry.offers(name, @studio, session(), on, "3123456789abcdef")
    settled(name)
    refute_received {:places_offered, _device_id}
  end

  test "an older session's word is not the computer's", %{name: name} do
    old = session()
    new = session()
    :ok = Registry.connected(name, @studio, %{since: @since, session: old, standing: :current})
    :ok = Registry.connected(name, @studio, %{since: @ended, session: new, standing: :current})
    :ok = Registry.offers(name, @studio, old, @offers, "0123456789abcdef")
    :ok = Registry.disconnected(name, @studio, old)
    settled(name)

    assert %{@studio => %{offers: [], session: ^new, since: @ended}} = Registry.live(name)
  end

  test "the session's end records when the home last heard it", %{name: name, home: home} do
    session = session()

    :ok =
      Registry.connected(name, @studio, %{since: @since, session: session, standing: :current})

    :ok = Registry.disconnected(name, @studio, session)
    settled(name)

    assert Registry.live(name) == %{}
    assert {:ok, %{@studio => %{seen_at: @ended}}} = Store.read_all(home)
  end

  test "a session that ends with no word is let go all the same", %{name: name} do
    session = session()

    :ok =
      Registry.connected(name, @studio, %{since: @since, session: session, standing: :current})

    assert_receive :computers_changed

    send(session, :stop)
    # The end is told as a change, once the registry saw the session go.
    assert_receive :computers_changed
    assert Registry.live(name) == %{}
  end

  test "a registry that does not run lists nothing" do
    assert Registry.live(:computers_registry_absent) == %{}
  end

  # A restart loses the live facts with the table; the new registry asks every
  # computer whose session is up to say them again (`Home.Link`'s
  # `announce_computers/1`), so the home's view is rebuilt, never left empty
  # under open sessions.
  test "a restart asks every open session to say its facts again", %{name: name} do
    session = session()

    :ok =
      Registry.connected(name, @studio, %{since: @since, session: session, standing: :current})

    settled(name)
    assert %{@studio => _live} = Registry.live(name)

    old = Process.whereis(name)
    ref = Process.monitor(old)
    Process.exit(old, :kill)
    assert_receive {:DOWN, ^ref, :process, ^old, :killed}

    assert_receive {:announce, ^name}, 10_000
    assert Registry.live(name) == %{}
  end
end
