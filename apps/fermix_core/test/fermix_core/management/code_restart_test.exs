defmodule FermixCore.Management.CodeRestartTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Home.ServerRestart
  alias FermixCore.Management.CodeRestart
  alias FermixCore.Management.Home
  alias FermixCore.Management.Lifecycle
  alias FermixCore.Management.Router
  alias FermixTestSupport.CatalogStub
  alias FermixTestSupport.CodingStore

  alias FermixTestSupport.WireSchema

  setup do
    store = CodingStore.start!()
    parent = self()

    server =
      start_supervised!(
        {Lifecycle,
         name: nil,
         coding_store: store,
         can_restart?: true,
         phone_check: fn -> :ok end,
         restart: fn ->
           send(parent, :restarted)
           :ok
         end,
         shutdown: fn ->
           send(parent, :shutdown)
           :ok
         end}
      )

    %{store: store, server: server}
  end

  defp request(c, params) do
    Router.route(
      %{
        request_id: "opaque",
        protocol_version: 2,
        method: "lifecycle.prepare_restart",
        params: params
      },
      lifecycle_server: c.server,
      operation_opts: [phone_calls: [in_progress?: fn -> false end]]
    )
  end

  defp decide(c, choice, revision),
    do: request(c, %{"coding_v" => 1, "choice" => choice, "revision" => revision})

  # A writer reserved and freed by name as the product frees one: a
  # preset's reservation and its finish.
  defp reserve(c, id, source \\ :code) do
    m = %{
      holder: id,
      source: source,
      roots: ["/test/#{id}"],
      generation: id,
      actor: "owner",
      home: "home",
      request_id: "r" <> id,
      digest: "id" <> id,
      action: "preset",
      expected_rev: 0,
      limit: 8
    }

    MachineStore.operation({:reserve, m}, server: c.store)
  end

  defp release(c, id), do: MachineStore.operation({:finish_preset, id, id}, server: c.store)

  # What a committed "Restart now" marks for the engine's stop to end.
  defp states(c) do
    assert {:ok, %{runs: runs}} = MachineStore.operation(:restart_snapshot, server: c.store)
    Enum.map(runs, & &1["state"])
  end

  test "a ledger fault while taking the restart hold is logged as a fault, not left as busy" do
    view = %{revision: "r1", count: 0, waiting: 0, runs: []}

    store =
      CatalogStub.start!(fn
        :restart_snapshot -> {:ok, view}
        {:restart, :hold, "r1", _} -> {:error, {:store_unavailable, :disk_io}}
      end)

    log =
      capture_log(fn ->
        assert {:error, :busy} =
                 CodeRestart.prepare(CodeRestart.new(coding_store: store), :ordinary)
      end)

    assert log =~ "coding ledger could not be checked"
    assert log =~ "disk_io"
  end

  test "an old client cannot restart over a Code writer, a new one gets a revision-checked decision",
       c do
    assert {:ok, _} = reserve(c, "a")

    # An old client shows the sentence it is given.
    assert {:error, :busy, %{"operation" => "lifecycle", "sentence" => one}} = request(c, %{})

    assert one ==
             "A coding session is still working, and restarting Fermix now would stop it. " <>
               "Let it finish, or stop it, then restart."

    assert {:error, {:coding_working, 1}} = Lifecycle.prepare(server: c.server)

    assert {:ok,
            %{
              "status" => "confirmation_required",
              "revision" => rev,
              "count" => 1,
              "waiting" => 0
            } = prompt} = request(c, %{"coding_v" => 1})

    refute inspect(prompt) =~ "/test/"
    assert {:ok, _} = reserve(c, "b", :one_shot)
    assert {:error, :busy, %{"sentence" => "2 coding sessions" <> _}} = request(c, %{})
    assert {:error, :busy, _} = decide(c, "now", rev)
    assert {:error, :invalid_params, _} = decide(c, "force", rev)
    assert {:ok, %{"count" => 2, "revision" => new}} = request(c, %{"coding_v" => 1})
    assert new != rev
    assert {:ok, %{"status" => "cancelled"}} = decide(c, "cancel", new)
    refute_received :shutdown
    assert states(c) == ["starting", "starting"]
  end

  test "server restart takes an atomic hold even when the first status reported idle", c do
    waiter = start_supervised!({ServerRestart, name: nil})
    parent = self()

    opts = [
      server_restart: waiter,
      coding_store: c.store,
      restarts_itself: true,
      restart_hold: fn -> nil end,
      restart: fn ->
        send(parent, :server_restart)
        :ok
      end
    ]

    assert {:ok, _} = reserve(c, "racing")
    assert {:error, {:unavailable, _, _}} = Home.restart(opts)
    refute_received :server_restart
    assert {:ok, _} = release(c, "racing")
    assert {:ok, %{"when" => "now"}} = Home.restart(opts)
    assert_received :server_restart
    assert {:error, :restart_pending} = reserve(c, "late")
  end

  test "losing the store cancels a deferral instead of leaving a phantom restart", c do
    assert {:ok, _} = reserve(c, "a")
    assert {:ok, %{"revision" => rev}} = request(c, %{"coding_v" => 1})
    assert {:ok, %{"status" => "deferred"}} = decide(c, "defer", rev)
    assert {:monitored_by, watchers} = Process.info(c.store, :monitored_by)
    assert c.server in watchers
    GenServer.stop(c.store)
    assert {:error, :busy, _} = request(c, %{"coding_v" => 1})
    send(c.server, {:coding_drained, rev})
    _ = :sys.get_state(c.server)
    refute_received :restarted
  end

  test "an owner deferral has no short lease, holds new admissions and remains cancellable", c do
    assert {:ok, _} = reserve(c, "a")
    assert {:ok, %{"revision" => rev}} = request(c, %{"coding_v" => 1})
    assert {:ok, %{"status" => "deferred"}} = decide(c, "defer", rev)
    refute Lifecycle.prepared?(server: c.server)
    assert {:error, :restart_pending} = reserve(c, "b")
    assert {:ok, %{"status" => "deferred", "revision" => ^rev}} = request(c, %{"coding_v" => 1})
    assert {:ok, %{"status" => "cancelled"}} = decide(c, "cancel", rev)
    assert {:ok, _} = reserve(c, "b", :one_shot)
    assert {:ok, %{"revision" => second}} = request(c, %{"coding_v" => 1})
    assert {:ok, %{"status" => "deferred"}} = decide(c, "defer", second)
    assert {:ok, _} = release(c, "b")
    refute_received :restarted
    assert {:ok, _} = release(c, "a")
    assert_receive :restarted
    refute_received :shutdown
  end

  test "restart now stops work only after commit, never on cancel, stale confirmation, or lease expiry",
       c do
    assert {:ok, _} = reserve(c, "a")
    assert {:ok, %{"revision" => rev}} = request(c, %{"coding_v" => 1})
    assert {:ok, %{"lease_id" => first}} = decide(c, "now", rev)
    assert {:error, :restart_pending} = reserve(c, "b")
    assert states(c) == ["starting"]
    assert {:ok, _} = Lifecycle.cancel(first, server: c.server)
    assert {:ok, %{"lease_id" => second}} = decide(c, "now", rev)
    send(c.server, {:lease_expired, second})
    refute Lifecycle.prepared?(server: c.server)
    assert {:ok, %{"lease_id" => third}} = decide(c, "now", rev)
    assert states(c) == ["starting"]
    assert {:ok, _} = Lifecycle.commit(third, server: c.server)
    assert states(c) == ["stopping"]
    assert_receive :shutdown
    refute_received :restarted
  end

  test "the restart export covers real previews and decisions without a hidden checkout", c do
    dir = Application.app_dir(:fermix_core, "priv/management")
    schema = dir |> Path.join("protocol.schema.json") |> File.read!() |> Jason.decode!()
    params = WireSchema.ref("lifecycle_prepare_restart_params")
    result = WireSchema.ref("lifecycle_prepare_restart_result")
    assert {:ok, _} = reserve(c, "one")
    preview = %{"coding_v" => 1}
    assert [] == WireSchema.errors(preview, params, schema)
    assert {:ok, %{"revision" => r, "runs" => [run]} = answer} = request(c, preview)
    assert [] == WireSchema.errors(answer, result, schema)
    assert run == %{"source" => "code", "state" => "starting"}
    refute [] == WireSchema.errors(%{preview | "coding_v" => 2}, params, schema)
    refute [] == WireSchema.errors(Map.put(answer, "path", "/secret"), result, schema)

    for line <- File.stream!(Path.join(dir, "fixtures/coding_restart.jsonl")) do
      %{"params" => input, "result" => expected} = Jason.decode!(line)
      assert [] == WireSchema.errors(input, params, schema)
      assert [] == WireSchema.errors(expected, result, schema)
      input = if input["choice"], do: Map.put(input, "revision", r), else: input
      assert {:ok, value} = request(c, input)
      assert [] == WireSchema.errors(value, result, schema)
      assert value["status"] == expected["status"]
    end
  end

  test "a changed writer set invalidates even a prepared interruption", c do
    assert {:ok, _} = reserve(c, "one")
    assert {:ok, %{"revision" => rev}} = request(c, %{"coding_v" => 1})
    assert {:ok, %{"lease_id" => id}} = decide(c, "now", rev)
    assert {:ok, _} = release(c, "one")
    assert {:error, :busy} = Lifecycle.commit(id, server: c.server)
    assert {:ok, _} = reserve(c, "other")
    refute_received :shutdown
    assert states(c) == ["starting"]
  end

  test "a new phone call at drain time releases the hold and prevents shutdown", c do
    parent = self()

    opts = [
      coding_store: c.store,
      can_restart?: true,
      phone_check: fn ->
        send(parent, :phone_checked)
        {:error, :phone_call}
      end,
      restart: fn ->
        send(parent, :restarted)
        :ok
      end
    ]

    other = start_supervised!(Supervisor.child_spec({Lifecycle, [name: nil] ++ opts}, id: :other))
    c = %{c | server: other}
    assert {:ok, _} = reserve(c, "one")
    assert {:ok, %{"revision" => rev}} = request(c, %{"coding_v" => 1})
    assert {:ok, %{"status" => "deferred"}} = decide(c, "defer", rev)
    assert {:ok, _} = release(c, "one")
    assert_receive :phone_checked
    refute Lifecycle.prepared?(server: other)
    assert {:ok, _} = reserve(c, "other")
    refute_received :restarted
  end

  test "an ordinary update cannot race a first launch between prepare and shutdown", c do
    assert {:ok, %{lease_id: id}} = Lifecycle.prepare(server: c.server)
    assert {:error, :restart_pending} = reserve(c, "a")
    assert {:ok, _} = Lifecycle.cancel(id, server: c.server)
    assert {:ok, _} = reserve(c, "a")
  end
end
