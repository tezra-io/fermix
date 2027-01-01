defmodule FermixCore.Coding.GrantTest do
  @moduledoc """
  The access a waiting message keeps: what is kept opens nothing by itself, is
  checked again each time, and ends with the pairing, the link or Code itself.
  """
  use ExUnit.Case, async: true

  alias FermixCore.Coding.Executor.AccountCheck
  alias FermixCore.Coding.Executor.AgentFacts
  alias FermixCore.Coding.Executor.Grant
  alias FermixCore.Coding.Executor.Link
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Home.DesktopLink
  alias FermixCore.Memory.Repo
  alias FermixTestSupport.CodingDriver
  alias FermixTestSupport.CodingStore
  alias FermixTestSupport.RepoFault
  alias FermixTestSupport.SafeRm

  @device "6f1e2d3c-4b5a-4968-8778-695a4b3c2d1e"

  setup do
    root = SafeRm.make_tmp_dir!("code-grant")
    on_exit(fn -> SafeRm.rm_rf!(root) end)
    # Code, and the computer's switch for it, as the test turns them.
    on = start_supervised!({Agent, fn -> %{code: true, link: true} end})
    %{root: root, on: on, store: CodingStore.start!()}
  end

  defp turn_off(ctx, what), do: Agent.update(ctx.on, &Map.put(&1, what, false))
  defp on?(ctx, what), do: Agent.get(ctx.on, &Map.fetch!(&1, what))

  # As the store keeps it: through JSON.
  defp kept(scope), do: scope |> Grant.keep() |> Jason.encode!() |> Jason.decode!()

  describe "on the home" do
    setup ctx do
      path = Path.join(ctx.root, "memory.db")
      child = {Repo, name: nil, enabled: true, coding_store: ctx.store, database_path: path}
      repo = :"code_grant_repo_#{System.unique_integer([:positive])}"
      start_supervised!({RepoFault, {repo, start_supervised!(child)}})
      missing = fn vendor, _ -> %{vendor: vendor, state: :missing, ready: false} end

      opts = [
        repo: repo,
        agent_facts: start_supervised!({AgentFacts, name: nil}),
        account_check: start_supervised!({AccountCheck, name: nil}),
        profile_mark: fn _ -> :fixture end,
        os_home: ctx.root,
        enabled?: fn -> on?(ctx, :code) end,
        check: missing,
        passive: missing,
        computers: fn -> {:ok, []} end,
        computer_name: "Garden VM",
        always_on?: false,
        epoch: 1
      ]

      opts = opts ++ CodingDriver.usage()
      who = %{device: "ph", client: :phone, caller: :independent, role: :primary, owner: "main"}
      {:ok, scope, _hello} = Service.open(Map.put(who, :pairing, "pair-1"), opts)
      go_on = CodingDriver.request(scope, "continue", %{"expected_rev" => 0})
      {:ok, _} = Service.call(scope, go_on)
      %{scope: scope, opts: opts}
    end

    test "gives the same device's scope back while the device may still work here", ctx do
      assert {:ok, scope} = Grant.resume(kept(ctx.scope), ctx.opts)
      same = ~w(client device owner actor home epoch executor_id binding_revision store)a
      assert Map.take(scope, same) == Map.take(ctx.scope, same)
      assert scope.authorized?.()
    end

    test "ends with the pairing, with the home's epoch and with Code", ctx do
      kept = kept(ctx.scope)
      assert {:error, moved} = Grant.resume(kept, Keyword.put(ctx.opts, :epoch, 2))
      assert Grant.ended?(moved)
      other = kept(%{ctx.scope | pairing: "pair-2"})
      assert {:error, unpaired} = Grant.resume(other, ctx.opts)
      assert Grant.ended?(unpaired)
      turn_off(ctx, :code)
      assert {:error, off} = Grant.resume(kept, ctx.opts)
      assert Grant.ended?(off)
    end

    test "has not ended when the home's store only cannot answer", ctx do
      asked? = &match?({:coding, :home_id}, &1)
      :ok = RepoFault.arm(ctx.opts[:repo], asked?, {:error, :repo_unavailable}, self())
      assert {:error, :repo_unavailable = reason} = Grant.resume(kept(ctx.scope), ctx.opts)
      refute Grant.ended?(reason)
    end

    # The executor's tree starts before the home's store, and looks at once at
    # what waited over the restart.
    test "has not ended while the home's store has yet to start", ctx do
      opts = Keyword.put(ctx.opts, :repo, :"code_grant_absent_#{System.unique_integer()}")
      assert {:error, :repo_unavailable = reason} = Grant.resume(kept(ctx.scope), opts)
      refute Grant.ended?(reason)
    end
  end

  describe "on a linked computer" do
    setup ctx do
      :ok = linked(ctx, @device, 5)
      switches = fn -> [enabled: true, reviewed: true, coding: on?(ctx, :link)] end
      opts = [store: ctx.store, enabled?: fn -> on?(ctx, :code) end]
      %{switches: switches, opts: opts, resume: opts ++ [link_home: ctx.root, switches: switches]}
    end

    defp linked(ctx, device, epoch) do
      relay = %{"url" => "https://relay.example.invalid", "quic_port" => 7842}

      primary = %{
        name: "north-box",
        gateway_pk: <<7::256>>,
        node_id: String.duplicate("a", 64),
        relays: [relay],
        relays_rev: String.duplicate("b", 16)
      }

      link = %{device_id: device, key: :file, primary: primary, epoch: epoch}
      DesktopLink.write(ctx.root, link)
    end

    # What the home sends this computer for one of its devices.
    defp asked(ctx, peer \\ @device) do
      offered = Link.detail(ctx.root, ctx.switches.(), ctx.opts ++ [passive: fn _, _ -> %{} end])
      {:ok, %{executor_id: id, binding_revision: rev}} = Link.parse(offered)
      req = %{"type" => "coding_continue", "executor_id" => id, "binding_revision" => rev}
      args = %{"request" => req, "home" => "home-1", "peer_id" => peer, "client" => "phone"}

      Link.authorize(Map.merge(args, %{"actor" => "ph", "device" => "ph", "stream" => "s"}), %{
        home: ctx.root,
        epoch: 5,
        coding: ctx.opts,
        live_switches: ctx.switches
      })
    end

    test "is checked against the link as it stands, with no request to answer", ctx do
      assert {:error, :link_denied} = asked(ctx, "0a1b2c3d-4e5f-4a6b-8c7d-9e8f7a6b5c4d")
      assert {:ok, %{home: "home-1", client: :phone} = scope} = asked(ctx)
      assert {:ok, again} = Grant.resume(kept(scope), ctx.resume)
      same = ~w(client device owner actor home epoch executor_id binding_revision store)a
      assert Map.take(again, same) == Map.take(scope, same)
      assert again.authorized?.()
      turn_off(ctx, :link)
      refute again.authorized?.()
      assert {:error, reason} = Grant.resume(kept(scope), ctx.resume)
      assert Grant.ended?(reason)
    end

    test "ends when the computer is linked anew or to no home", ctx do
      {:ok, scope} = asked(ctx)
      :ok = linked(ctx, @device, 6)
      assert {:error, moved} = Grant.resume(kept(scope), ctx.resume)
      assert Grant.ended?(moved)
      :ok = linked(ctx, @device, 5)
      assert {:ok, _} = Grant.resume(kept(scope), ctx.resume)
      {:ok, :revoked} = MachineStore.operation({:binding, :revoke}, server: ctx.store)
      assert {:error, gone} = Grant.resume(kept(scope), ctx.resume)
      assert Grant.ended?(gone)
    end
  end
end
