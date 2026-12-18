defmodule FermixCore.Coding.SyncTest do
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Sync
  alias FermixCore.Computers.Outcome
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.SafeRm

  setup do
    home = SafeRm.make_tmp_dir!("code-sync")
    on_exit(fn -> SafeRm.rm_rf!(home) end)
    file = MachineStore.path(home)
    store = start_supervised!({MachineStore, name: nil, path: file, open?: true})
    db = Path.join(home, "memory.db")

    repo =
      start_supervised!({Repo, name: nil, enabled: true, database_path: db, coding_store: store})

    registry = :"sync_streams_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    {:ok, _} = Registry.register(registry, {:index, "home", "main"}, :desktop)
    %{repo: repo, registry: registry}
  end

  # The linked computer answers the home's watch with no events and one
  # signal, which the home passes on to the owner's apps.
  defp pulled(ctx, signal) do
    answer = %Outcome{
      status: :ok,
      computer: "computer",
      result: %{"result" => %{"events" => [], "signal" => signal}}
    }

    s = %{
      peer: %{device_id: "computer"},
      home: "home",
      owner: "main",
      actor: "owner",
      device: "phone",
      client: :phone,
      epoch: 1,
      binding_revision: 1,
      executor_id: "lab",
      repo: ctx.repo,
      authorized?: fn -> true end,
      opts: [invoke: fn _, _, _, _, _, _ -> {:ok, answer} end, registry: ctx.registry]
    }

    Sync.pull(s)
  end

  test "a linked computer's tail end reaches the owner's apps as a turn's words do", ctx do
    for status <- ~w(completed tail_ended) do
      assert {:ok, 0} = pulled(ctx, %{"kind" => "activity", "task" => "t1", "status" => status})
      assert_received {:coding_activity, "lab", "t1", ^status}
    end

    assert {:ok, 0} = pulled(ctx, %{"kind" => "activity", "task" => "t1", "status" => "unheard"})
    refute_received {:coding_activity, _, _, _}
  end
end
