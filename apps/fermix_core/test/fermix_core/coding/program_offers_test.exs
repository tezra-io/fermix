defmodule FermixCore.Coding.ProgramOffersTest do
  # What a harness's program last offered to choose from, as it opened a session: kept in the
  # executor's store for the account it was signed in to, and read as the harness's facts.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Exqlite.Sqlite3
  alias FermixCore.Coding.Executor.AgentFacts
  alias FermixCore.Coding.Executor.ProgramOffers
  alias FermixCore.Harness.MachineStore
  alias FermixTestSupport.SafeRm

  @models %{
    "kind" => "model",
    "name" => "Model",
    "value" => "marble-2",
    "choices" => [
      %{"value" => "marble-2", "name" => "Marble 2"},
      %{"value" => "slate-4", "name" => "Slate 4"}
    ]
  }
  @levels %{
    "kind" => "thought_level",
    "name" => "Thinking Level",
    "value" => "high",
    "choices" => [
      %{"value" => "low", "name" => "Low"},
      %{"value" => "high", "name" => "High"},
      %{"value" => "xhigh", "name" => "Extra"}
    ]
  }

  setup do
    home = SafeRm.make_tmp_dir!("code-program-offers")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    moment = start_supervised!({Agent, fn -> 1_799_000_000 end})
    %{path: MachineStore.path(home), moment: moment}
  end

  defp store!(ctx, id) do
    clock = fn -> Agent.get(ctx.moment, & &1) end
    child = {MachineStore, name: nil, path: ctx.path, open?: true, clock: clock}
    start_supervised!(Supervisor.child_spec(child, id: id))
  end

  defp catalog(store, op), do: MachineStore.operation({:catalog, op}, server: store)

  defp rows(ctx, sql) do
    {:ok, db} = Sqlite3.open(ctx.path, mode: :readonly)

    try do
      {:ok, stmt} = Sqlite3.prepare(db, sql)
      {:ok, rows} = Sqlite3.fetch_all(db, stmt)
      :ok = Sqlite3.release(db, stmt)
      rows
    after
      :ok = Sqlite3.close(db)
    end
  end

  describe "what a turn's session is offered" do
    setup ctx do
      registry = :"program_offers_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :duplicate, name: registry})
      facts = start_supervised!({AgentFacts, name: nil})
      opts = [registry: registry, agent_facts: facts]
      %{s: %{home: "home", owner: "owner", store: store!(ctx, :store), opts: opts}}
    end

    defp bound(fields), do: Map.merge(%{"type" => "bound", "native_id" => "s-1"}, fields)

    test "is kept for the account whose session it is", %{s: s} do
      event = bound(%{"offer" => [@models]})
      assert ProgramOffers.keep(s, "antigravity", "plum", event) == :ok
      assert catalog(s.store, {:offer, "antigravity", "plum"}) == {:ok, [@models]}

      # A driver that says nothing of it, and a session whose account is not known, move nothing.
      assert ProgramOffers.keep(s, "antigravity", "plum", bound(%{})) == :ok
      assert ProgramOffers.keep(s, "antigravity", nil, bound(%{"offer" => [@levels]})) == :ok
      assert catalog(s.store, {:offer, "antigravity", "plum"}) == {:ok, [@models]}

      assert ProgramOffers.drop(s, "antigravity") == :ok
      assert catalog(s.store, {:offer, "antigravity", "plum"}) == {:ok, nil}
    end

    test "is not kept in a form that no menu could be made of", %{s: s} do
      for odd <- [
            nil,
            %{},
            ["model"],
            [%{"kind" => "model"}],
            [Map.delete(@models, "value")],
            [%{@models | "choices" => nil}],
            [%{@models | "choices" => [%{"value" => "marble-2"}]}],
            [%{@models | "choices" => ["marble-2"]}],
            [@levels, %{@models | "name" => 2}]
          ] do
        event = bound(%{"offer" => odd})
        kept = ProgramOffers.keep(s, "antigravity", "plum", event)
        assert kept == {:error, :invalid_offer}, inspect(odd)
      end

      assert catalog(s.store, {:offer, "antigravity", "plum"}) == {:ok, nil}
    end
  end

  describe "the offer kept of a harness" do
    test "is the newest one, for the account it was made to, and outlives the store", ctx do
      store = store!(ctx, :before)
      assert catalog(store, {:offer, "antigravity", "plum"}) == {:ok, nil}

      assert catalog(store, {:offered, "antigravity", "plum", [@models, @levels]}) ==
               {:ok, :changed}

      assert catalog(store, {:offer, "antigravity", "plum"}) == {:ok, [@models, @levels]}

      # Neither another account's nor another harness's, and none where no account is known.
      assert catalog(store, {:offer, "antigravity", "fig"}) == {:ok, nil}
      assert catalog(store, {:offer, "antigravity", nil}) == {:ok, nil}
      assert catalog(store, {:offer, "codex", "plum"}) == {:ok, nil}

      # The same one again is no news, and is kept as said later.
      Agent.update(ctx.moment, &(&1 + 60))
      assert catalog(store, {:offered, "antigravity", "plum", [@models, @levels]}) == {:ok, :same}
      table = "SELECT agent,account,offered_at FROM coding_program_offers"
      assert rows(ctx, table) == [["antigravity", "plum", 1_799_000_060]]

      # A program whose own default moved says something else.
      moved = %{@models | "value" => "slate-4"}
      assert catalog(store, {:offered, "antigravity", "plum", [moved]}) == {:ok, :changed}
      assert catalog(store, {:offered, "codex", "plum", [@levels]}) == {:ok, :changed}
      :ok = stop_supervised(:before)

      store = store!(ctx, :after)
      assert catalog(store, {:offer, "antigravity", "plum"}) == {:ok, [moved]}
      assert catalog(store, {:offer, "codex", "plum"}) == {:ok, [@levels]}
    end

    test "gives way to the next account's, and is dropped for one harness alone", ctx do
      store = store!(ctx, :store)
      assert catalog(store, {:offered, "antigravity", "plum", [@models]}) == {:ok, :changed}
      assert catalog(store, {:offered, "codex", "plum", [@models]}) == {:ok, :changed}
      assert catalog(store, {:offered, "antigravity", "fig", [@models]}) == {:ok, :changed}
      assert catalog(store, {:offer, "antigravity", "plum"}) == {:ok, nil}
      assert catalog(store, {:offer, "antigravity", "fig"}) == {:ok, [@models]}

      assert catalog(store, {:drop_offer, "antigravity"}) == {:ok, :changed}
      assert catalog(store, {:offer, "antigravity", "fig"}) == {:ok, nil}
      assert catalog(store, {:offer, "codex", "plum"}) == {:ok, [@models]}
      assert catalog(store, {:drop_offer, "antigravity"}) == {:ok, :same}
    end

    # A program that offers nothing is told apart from none that was asked only by the row.
    test "of nothing to choose from changes nothing where there was none", ctx do
      store = store!(ctx, :store)
      assert catalog(store, {:offered, "antigravity", "plum", []}) == {:ok, :same}
      assert catalog(store, {:offer, "antigravity", "plum"}) == {:ok, []}
      assert catalog(store, {:offered, "antigravity", "plum", [@models]}) == {:ok, :changed}
      assert catalog(store, {:offered, "antigravity", "plum", []}) == {:ok, :changed}
    end

    test "that cannot be read back is none, and the log says so", ctx do
      store = store!(ctx, :store)
      assert catalog(store, {:offered, "antigravity", "plum", [@models]}) == {:ok, :changed}
      :ok = stop_supervised(:store)
      {:ok, db} = Sqlite3.open(ctx.path)
      :ok = Sqlite3.execute(db, "UPDATE coding_program_offers SET offer='[{'")
      :ok = Sqlite3.close(db)

      store = store!(ctx, :again)
      read = fn -> assert catalog(store, {:offer, "antigravity", "plum"}) == {:ok, nil} end
      assert capture_log(read) =~ "What antigravity offered to choose from could not be read"
      assert catalog(store, {:offered, "antigravity", "plum", [@models]}) == {:ok, :changed}
      assert catalog(store, {:offer, "antigravity", "plum"}) == {:ok, [@models]}
    end
  end
end
