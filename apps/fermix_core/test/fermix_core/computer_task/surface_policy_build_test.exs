defmodule FermixCore.ComputerTask.SurfacePolicyBuildTest do
  # Compiles the policy with Mix's environment set to another build's, and Mix's
  # environment is one value for the whole VM: no concurrently running test may
  # see it changed, so this module runs alone.
  use ExUnit.Case, async: false

  alias FermixCore.ComputerTask.SurfacePolicy
  alias FermixTestSupport.TestSourceScan

  @source "apps/fermix_core/lib/fermix_core/computer_task/surface_policy.ex"
  @definition "defmodule FermixCore.ComputerTask.SurfacePolicy do"
  @target %{
    "app" => "WindowControlFixture",
    "title" => "Window Control Fixture",
    "identity" => nil
  }
  @finder %{
    "app" => "Finder",
    "title" => "Quarterly plan.pdf Info",
    "identity" => %{"bundle_id" => "com.apple.finder", "team_id" => nil, "apple" => true}
  }

  # The policy compiled the way a release compiles it: the module's own source,
  # renamed, with Mix's environment :prod while it compiles. Its compiled-in
  # build is then :prod, so it admits Finder's Info windows, a reviewed app
  # whose process proves it is Apple's own, and never the fixture (M119
  # section 08, design step 5).
  test "the policy compiled for :prod admits Finder's Info windows alone, never the fixture" do
    probe = compiled_for(:prod)

    assert [%{id: "finder_get_info"}] = probe.reviewed()
    assert probe.admits_any?()
    assert probe.for_target(@target) == :none
    assert {:ok, %{id: "finder_get_info"}} = probe.for_target(@finder)

    for policy <- probe.reviewed() do
      assert probe.validate(policy) == :ok, policy.id
      assert match?({:apple, _bundle_id}, policy.app), "#{policy.id} names its app by no proof"
    end
  end

  # The same source compiled for :dev admits the fixture too, and so does the
  # test build this suite runs in: the :prod probe above is not vacuous.
  test "the policy compiled for :dev, and this test build, admit the fixture window too" do
    probe = compiled_for(:dev)

    assert [%{app: {:named, "WindowControlFixture"}}, %{id: "finder_get_info"}] = probe.reviewed()
    assert probe.admits_any?()
    assert {:ok, %{id: "m119_window_control_fixture"}} = probe.for_target(@target)

    assert SurfacePolicy.admits_any?()
    assert {:ok, _fixture} = SurfacePolicy.for_target(@target)
  end

  defp compiled_for(build) do
    probe = Module.concat(__MODULE__, "#{build}_probe" |> Macro.camelize())
    source = TestSourceScan.read!(Path.join(TestSourceScan.umbrella_root(), @source))
    renamed = String.replace(source, @definition, "defmodule #{inspect(probe)} do")
    assert renamed != source, "#{@source} no longer defines #{@definition}"

    {modules, diagnostics} = compile_in(build, renamed)
    assert diagnostics == [], "the #{build} compile warned: #{inspect(diagnostics)}"
    assert [{^probe, _binary}] = modules

    on_exit(fn ->
      :code.purge(probe)
      :code.delete(probe)
    end)

    probe
  end

  defp compile_in(build, source) do
    previous = Mix.env()
    Mix.env(build)

    try do
      Code.with_diagnostics(fn ->
        Code.compile_string(source, "surface_policy_#{build}_probe.ex")
      end)
    after
      Mix.env(previous)
    end
  end
end
