defmodule FermixCore.Tools.ComputerTaskTest do
  @moduledoc """
  `computer_task`, the operator-only capability (M119 section 12, "Core",
  "Single dispatch", "Tracing without another job system"): entered through
  `Capability.execute/3` like every tool, one `[:fermix, :tool, :exec]` per
  invocation marked engine-dispatched, counts and durations with no content,
  no provider event on its path, and no surface anywhere a model or a person
  could reach it: no registry holds it, with Computer Use on or off, and a
  build that admits no reviewed surface offers it nowhere.

  Every helper reply is the window-control double's. async: false, because
  the computer-use tree is one per VM and the prod compile probe sets Mix's
  environment, which is one value for the whole VM.
  """

  use ExUnit.Case, async: false

  alias FermixCore.Capabilities.Builtin
  alias FermixCore.Capabilities.BuiltinSeeder
  alias FermixCore.Capabilities.Capability
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Capabilities.UntrustedContent
  alias FermixCore.ComputerUse.Config
  alias FermixCore.ComputerUse.SessionManager
  alias FermixCore.ComputerUse.Supervisor, as: CuSupervisor
  alias FermixCore.Tools.ComputerTask
  alias FermixTestSupport.TelemetryCapture
  alias FermixTestSupport.TestSourceScan
  alias FermixTestSupport.WindowControlDouble, as: Double

  @scope "scope-91d4"
  @policy_source "apps/fermix_core/lib/fermix_core/computer_task/surface_policy.ex"
  @policy_definition "defmodule FermixCore.ComputerTask.SurfacePolicy do"

  describe "an invocation" do
    setup do
      world = start_supervised!(Double.child_spec(self()))
      owner = start_supervised!(%{id: :owner, start: {Agent, :start_link, [fn -> nil end]}})
      start_supervised!(CuSupervisor)
      config = Config.normalize(enabled: true)
      previous = Application.get_env(:fermix_core, :computer_use)
      Application.put_env(:fermix_core, :computer_use, enabled: true)
      on_exit(fn -> restore(:computer_use, previous) end)

      {:ok, opened} =
        SessionManager.ensure_scope(config, turn("voice_delegation_500"),
          scope: @scope,
          owner: owner,
          window_id: Double.window_id(),
          parent_session: "voice_live:61",
          driver: Double.driver(world)
        )

      %{world: world, generation: opened.generation}
    end

    test "runs through Capability.execute and records one engine-dispatched exec", ctx do
      id = "voice_delegation_#{System.unique_integer([:positive])}"
      TelemetryCapture.attach([[:fermix, :tool, :exec]], session_id: id)
      TelemetryCapture.attach([[:fermix, :provider, :call]], session_id: id)
      :ok = SessionManager.name_turn(@scope, id)

      context =
        turn(id, %{computer_task_scope: %{scope: @scope, generation: ctx.generation}})

      assert {:ok, %{success: true, output: output} = result} =
               Capability.execute(
                 ComputerTask.capability(),
                 %{"instruction" => "Open Layout, turn on Grid and show Guides."},
                 context
               )

      assert output == "Layout is open. Grid was already on. I turned on Guides."
      # The outcome's codes, which the call reads for a window gone (M119 S2b).
      assert result.computer_task == %{status: :verified, reason: nil}
      assert Double.state(ctx.world, :guides)

      assert_receive {:telemetry, [:fermix, :tool, :exec], %{duration_ms: ms}, meta}
      assert is_integer(ms) and ms >= 0
      refute_received {:telemetry, [:fermix, :tool, :exec], _, _}
      refute_received {:telemetry, [:fermix, :provider, :call], _, _}

      assert meta.tool == "computer_task"
      assert meta.success == true
      assert meta.dispatched_by == "engine"
      assert meta.ct_status == :verified
      assert meta.ct_goals == 3
      assert meta.ct_done == 3
      assert meta.ct_reads == 5
      assert meta.ct_writes == 2
      assert meta.ct_verifications == 3
      assert meta.ct_refusals == 0
      assert meta.ct_stops == 0
      assert is_integer(meta.ct_read_ms) and is_integer(meta.ct_write_ms)
      assert meta.ct_any_input == true
      assert meta.ct_last_dispatch == :sent
      assert meta.cu_session =~ "cua_"

      # No content: no instruction, label, candidate, id from the window, or
      # image, whatever the capture posture.
      refute Map.has_key?(meta, :input)
      refute Map.has_key?(meta, :output)
      rendered = inspect(meta)

      for word <- ["Layout", "Grid", "Guides", "WindowControlFixture", "t-1", "e1"] do
        refute rendered =~ word, "the exec row carries #{inspect(word)}"
      end
    end

    test "a turn with no scope handle is refused, with its one exec event", _ctx do
      id = "voice_delegation_#{System.unique_integer([:positive])}"
      TelemetryCapture.attach([[:fermix, :tool, :exec]], session_id: id)

      assert {:ok, %{success: false, error: error} = result} =
               ComputerTask.execute(%{"instruction" => "turn on Sidebar"}, turn(id))

      assert is_binary(error)
      assert result.computer_task == %{status: :stopped, reason: :stopped}
      assert_receive {:telemetry, [:fermix, :tool, :exec], _, %{tool: "computer_task"} = meta}
      assert meta.success == false
      assert meta.ct_status == :stopped
      refute_received {:telemetry, [:fermix, :tool, :exec], _, _}
    end

    # The handle and the named turn are not authority: who asks is read for
    # each invocation, through the door the call uses.
    test "a guest's, a worker's or an unattended turn changes nothing, holding the handle", ctx do
      for extra <- [
            %{source_trust: :guest},
            %{subagent_depth: 1},
            %{computer_use_origin: :unattended}
          ] do
        id = "voice_delegation_#{System.unique_integer([:positive])}"
        :ok = SessionManager.name_turn(@scope, id)
        handle = %{computer_task_scope: %{scope: @scope, generation: ctx.generation}}

        assert {:ok, %{success: false}} =
                 Capability.execute(
                   ComputerTask.capability(),
                   %{"instruction" => "turn off Sidebar"},
                   turn(id, Map.merge(handle, extra))
                 )

        assert Double.state(ctx.world, :sidebar) == true, inspect(extra)
        refute_received {:double_request, "toggle", _}
      end
    end

    # A crash under the task still records the call's one exec event, with
    # no outcome to count, and then goes on to the caller as it was.
    test "a crash under the task records its one exec event, then raises", _ctx do
      id = "voice_delegation_#{System.unique_integer([:positive])}"
      TelemetryCapture.attach([[:fermix, :tool, :exec]], session_id: id)
      context = turn(id, %{computer_use_config: %{enabled?: true}})

      assert_raise FunctionClauseError, fn ->
        ComputerTask.execute(%{"instruction" => "turn on Sidebar"}, context)
      end

      assert_receive {:telemetry, [:fermix, :tool, :exec], %{duration_ms: ms}, meta}
      assert is_integer(ms) and ms >= 0
      assert meta.tool == "computer_task"
      assert meta.success == false
      assert meta.dispatched_by == "engine"
      assert meta.error_code == "crashed"
      refute Map.has_key?(meta, :ct_status)
      refute_received {:telemetry, [:fermix, :tool, :exec], _, _}
    end

    test "an instruction that is not text is refused before anything is read", ctx do
      id = "voice_delegation_#{System.unique_integer([:positive])}"
      :ok = SessionManager.name_turn(@scope, id)
      context = turn(id, %{computer_task_scope: %{scope: @scope, generation: ctx.generation}})

      assert {:ok, %{success: false}} = ComputerTask.execute(%{"instruction" => 42}, context)
      refute_received {:double_request, "elements", _}
    end
  end

  describe "its surface" do
    test "is :gui_control, hidden from every agent and owner-only" do
      capability = ComputerTask.capability()

      assert %Capability{name: "computer_task", policy_class: :gui_control} = capability
      assert capability.hidden_from_agent?
      assert capability.owner_only?
      assert UntrustedContent.external?(capability)
      assert capability == Builtin.from_tool_module(ComputerTask)
      assert ComputerTask in BuiltinSeeder.builtin_tool_modules()
    end

    test "no registry holds it, with Computer Use ready or not" do
      refute ComputerTask in BuiltinSeeder.computer_use_modules(ready?: true)
      refute ComputerTask in BuiltinSeeder.computer_use_modules(ready?: false)

      registry = :"computer_task_reg_#{System.unique_integer([:positive])}"
      start_supervised!({CapabilityRegistry, name: registry})
      :ignore = BuiltinSeeder.start_link(capability_registry: registry, always_on_server: false)

      assert CapabilityRegistry.find(registry, "computer_task") == :error
      refute "computer_task" in Enum.map(CapabilityRegistry.list(registry), & &1.name)
    end

    test "is offered only with Computer Use on, in a build that admits a surface" do
      assert ComputerTask.offered?(Config.normalize(enabled: true))
      refute ComputerTask.offered?(Config.normalize(enabled: false))
    end

    # Look only (`access: :strict`, from the sandbox's strict mode) refuses
    # every change, so a scope opened there could do nothing (M119).
    test "is not offered while Computer Use may only look" do
      for access <- [:standard, :open],
          do: assert(ComputerTask.offered?(%{Config.normalize(enabled: true) | access: access}))

      refute ComputerTask.offered?(%{Config.normalize(enabled: true) | access: :strict})
    end

    # The policy compiled as a release compiles it admits no surface, so the
    # offer is withdrawn there with Computer Use on (S1a's surface build test
    # holds the policy itself; this holds the offer that reads it).
    test "a build compiled for :prod offers it nowhere" do
      probe = policy_compiled_for(:prod)

      refute probe.admits_any?()
      refute ComputerTask.offered?(Config.normalize(enabled: true), probe)
      assert ComputerTask.unoffered(Config.normalize(enabled: true), probe) == :no_surface
    end

    # One resolver: the call's window control names its withheld reason from
    # this, so it can never disagree with whether the tool is offered.
    test "says why it is not offered, and nothing when it is" do
      assert ComputerTask.unoffered(Config.normalize(enabled: true)) == nil
      assert ComputerTask.unoffered(Config.normalize(enabled: false)) == :computer_use_off

      assert ComputerTask.unoffered(%{Config.normalize(enabled: true) | access: :strict}) ==
               :computer_use_off
    end
  end

  defp turn(id, extra \\ %{}) do
    Map.merge(
      %{computer_use_origin: :voice, session_id: id, agent_name: "main", source_trust: :operator},
      extra
    )
  end

  defp restore(key, nil), do: Application.delete_env(:fermix_core, key)
  defp restore(key, value), do: Application.put_env(:fermix_core, key, value)

  defp policy_compiled_for(build) do
    probe = Module.concat(__MODULE__, "#{build}_policy_probe" |> Macro.camelize())
    source = TestSourceScan.read!(Path.join(TestSourceScan.umbrella_root(), @policy_source))
    renamed = String.replace(source, @policy_definition, "defmodule #{inspect(probe)} do")
    assert renamed != source, "#{@policy_source} no longer defines #{@policy_definition}"

    previous = Mix.env()
    Mix.env(build)

    {modules, diagnostics} =
      try do
        Code.with_diagnostics(fn -> Code.compile_string(renamed, "computer_task_probe.ex") end)
      after
        Mix.env(previous)
      end

    assert diagnostics == []
    assert [{^probe, _binary}] = modules

    on_exit(fn ->
      :code.purge(probe)
      :code.delete(probe)
    end)

    probe
  end
end
