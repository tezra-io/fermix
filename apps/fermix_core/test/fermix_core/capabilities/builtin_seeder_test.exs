defmodule FermixCore.Capabilities.BuiltinSeederTest do
  use ExUnit.Case, async: false

  alias Fermix.CLI.Upgrade.Manifest
  alias FermixCore.Capabilities.Builtin
  alias FermixCore.Capabilities.BuiltinSeeder
  alias FermixCore.Capabilities.Registry, as: CapabilityRegistry
  alias FermixCore.Harness.Config, as: HarnessConfig

  # The computer-use tool is the only conditionally-seeded built-in that depends on
  # host state (`ComputerUse.ready?/0` = enabled + sidecar installed + permissions).
  # These tests pin both ends of that gate: off (the default) seeds nothing; a ready
  # daemon seeds it with the explicit `:gui_control` classification — never the
  # silent `:read_only` default that would misclassify the most dangerous tool.
  setup do
    prev_home = System.get_env("FERMIX_HOME")
    prev_cu = Application.get_env(:fermix_core, :computer_use)
    prev_plugins = Application.get_env(:fermix_core, :plugins)
    prev_harness = Application.get_env(:fermix_core, :harness)

    home =
      Path.join([
        System.tmp_dir!(),
        "fermix-builtin-seeder",
        "home-#{System.unique_integer([:positive])}"
      ])

    File.mkdir_p!(home)
    System.put_env("FERMIX_HOME", home)

    on_exit(fn ->
      restore_env(:computer_use, prev_cu)
      restore_env(:plugins, prev_plugins)
      put_or_delete_env(:harness, prev_harness)

      case prev_home do
        nil -> System.delete_env("FERMIX_HOME")
        value -> System.put_env("FERMIX_HOME", value)
      end

      FermixTestSupport.SafeRm.rm_rf(home)
    end)

    registry_name = :"cu_seeder_reg_#{System.unique_integer([:positive])}"
    {:ok, _pid} = CapabilityRegistry.start_link(name: registry_name)

    {:ok, {os, arch}} = Manifest.target_for_host()
    %{home: home, registry: registry_name, target: "#{os}-#{arch}"}
  end

  defp restore_env(_key, nil), do: :ok
  defp restore_env(key, value), do: Application.put_env(:fermix_core, key, value)

  defp put_or_delete_env(key, nil), do: Application.delete_env(:fermix_core, key)
  defp put_or_delete_env(key, value), do: Application.put_env(:fermix_core, key, value)

  defp seed(registry), do: BuiltinSeeder.start_link(capability_registry: registry)

  test "does NOT seed computer_use when the feature is disabled (default)", %{registry: reg} do
    Application.put_env(:fermix_core, :computer_use, enabled: false)

    :ignore = seed(reg)

    assert CapabilityRegistry.find(reg, "computer_use") == :error
    # Sanity: the rest of the catalog still seeds.
    assert {:ok, _shell} = CapabilityRegistry.find(reg, "shell")
  end

  test "does NOT seed computer_use when enabled but the sidecar is not installed", %{
    registry: reg
  } do
    Application.put_env(:fermix_core, :computer_use, enabled: true)

    :ignore = seed(reg)

    assert CapabilityRegistry.find(reg, "computer_use") == :error
  end

  # The installed-check resolves through Compux.Binary.target/0, which supports
  # fewer hosts than Manifest.target_for_host/0 (no linux-aarch64) — on those
  # hosts an installed sidecar is impossible, so this test cannot pass there.
  case Compux.Binary.target() do
    {:ok, _target} ->
      :ok

    {:error, reason} ->
      @tag skip: "compux sidecar unsupported on this host: #{inspect(reason)}"
  end

  test "seeds computer_use with :gui_control when enabled AND the sidecar is installed", %{
    home: home,
    registry: reg,
    target: target
  } do
    install_dev_local_sidecar(home, target)
    Application.put_env(:fermix_core, :computer_use, enabled: true)
    Application.put_env(:fermix_core, :plugins, dev_local: Path.join(home, "dev-plugins"))

    :ignore = seed(reg)

    assert {:ok, cap} = CapabilityRegistry.find(reg, "computer_use")
    assert cap.policy_class == :gui_control
    assert cap.metadata.category == :computer
  end

  # M97 §6.4: a server with no screen of its own registers the tool when it may
  # drive a computer's (a primary); each turn then offers it only while a
  # screen is in reach (`Tools.ComputerUse.advertise?/1`).
  describe "computer_use_modules/1 gating" do
    test "a screenless primary that may drive a computer's screen registers the tool" do
      assert BuiltinSeeder.computer_use_modules(ready?: false, drives_computers?: true) ==
               [FermixCore.Tools.ComputerUse]
    end

    test "neither a screen here nor a computer's registers nothing" do
      assert BuiltinSeeder.computer_use_modules(ready?: false, drives_computers?: false) == []
    end

    test "a ready host registers it whatever its computers" do
      assert BuiltinSeeder.computer_use_modules(ready?: true, drives_computers?: false) ==
               [FermixCore.Tools.ComputerUse]
    end

    test "under mix test the computers half is off, so the shared registry is unchanged" do
      assert BuiltinSeeder.computer_use_modules(ready?: false) == []
    end
  end

  # --- Coding-harness seeding gate (§7.3 boot snapshot) -------------------

  describe "harness_modules/1 gating" do
    test "seeds nothing when the harness is disabled, even if both CLIs are present" do
      assert BuiltinSeeder.harness_modules(
               harness_enabled: false,
               vendor_available_fn: fn _vendor -> true end
             ) == []
    end

    test "seeds nothing when enabled but no vendor CLI is detected" do
      assert BuiltinSeeder.harness_modules(
               harness_enabled: true,
               vendor_available_fn: fn _vendor -> false end
             ) == []
    end

    test "codex-only detection seeds codex_run plus the shared history tools" do
      modules =
        BuiltinSeeder.harness_modules(
          harness_enabled: true,
          vendor_available_fn: fn
            "codex" -> true
            _ -> false
          end
        )

      assert FermixCore.Tools.CodexRun in modules
      refute FermixCore.Tools.ClaudeCodeRun in modules
      assert FermixCore.Tools.ListCodingRuns in modules
      assert FermixCore.Tools.GetCodingRun in modules
      assert FermixCore.Tools.CancelCodingRun in modules
    end

    test "claude-only detection seeds claude_code_run plus the shared history tools" do
      modules =
        BuiltinSeeder.harness_modules(
          harness_enabled: true,
          vendor_available_fn: fn
            "claude" -> true
            _ -> false
          end
        )

      assert FermixCore.Tools.ClaudeCodeRun in modules
      refute FermixCore.Tools.CodexRun in modules
      assert FermixCore.Tools.ListCodingRuns in modules
    end

    test "both CLIs seed both run tools once each" do
      modules =
        BuiltinSeeder.harness_modules(
          harness_enabled: true,
          vendor_available_fn: fn _vendor -> true end
        )

      assert FermixCore.Tools.CodexRun in modules
      assert FermixCore.Tools.ClaudeCodeRun in modules
      assert Enum.count(modules, &(&1 == FermixCore.Tools.CodexRun)) == 1
    end

    test "all harness tools are in the classification-coverage list unconditionally" do
      coverage = BuiltinSeeder.builtin_tool_modules()

      for module <- [
            FermixCore.Tools.CodexRun,
            FermixCore.Tools.ClaudeCodeRun,
            FermixCore.Tools.ListCodingRuns,
            FermixCore.Tools.GetCodingRun,
            FermixCore.Tools.CancelCodingRun
          ] do
        assert module in coverage
      end
    end
  end

  # The whole surface, not one list: the classification-coverage list, the seed
  # a boot makes by itself, and every family a switch, this computer or a vendor
  # CLI adds, each registered through the seeder's own door. A tool's name and
  # all the text a model reads of it are checked.
  describe "every tool the seeder can register" do
    @codex_cloud ~r/codex[\s_-]*cloud|cloud (run|rail|task)|stop[\s_-]*tracking/i

    test "none runs, follows or names a Codex Cloud task, whatever the switches" do
      seeds = for {seed, opts} <- every_seed(), do: {seed, registered(opts)}

      assert for({seed, []} <- seeds, do: seed) == []

      assert for({seed, tools} <- seeds, tool <- tools, codex_cloud?(tool), do: {seed, tool.name}) ==
               []
    end

    test "no name is still classified as a Codex Cloud tool" do
      assert Enum.filter(Builtin.classified_names(), &(&1 =~ @codex_cloud)) == []
    end

    defp every_seed do
      [
        {"the coverage list", [tool_modules: BuiltinSeeder.builtin_tool_modules()]},
        {"a boot's own seed", []},
        {"an Always On server's own seed", [always_on_server: true]}
      ] ++ computer_seeds() ++ harness_seeds()
    end

    defp computer_seeds do
      for ready? <- [true, false], drives? <- [true, false], ready? or drives? do
        modules = BuiltinSeeder.computer_use_modules(ready?: ready?, drives_computers?: drives?)
        {"a screen (here #{ready?}, a computer's #{drives?})", [tool_modules: modules]}
      end
    end

    # The settings half goes through the section's own reader, so a file that
    # holds the retired switch is one of the combinations.
    defp harness_seeds do
      for section <- [%{}, %{"cloud_enabled" => true}, %{"cloud_enabled" => false}],
          vendors <- [["codex"], ["claude"], ["codex", "claude"]] do
        Application.put_env(:fermix_core, :harness, HarnessConfig.normalize(section))

        modules =
          BuiltinSeeder.harness_modules(
            harness_enabled: true,
            vendor_available_fn: &(&1 in vendors)
          )

        {"#{inspect(vendors)} with #{inspect(section)}", [tool_modules: modules]}
      end
    end

    defp registered(opts) do
      registry = :"seeder_reg_#{System.unique_integer([:positive])}"
      start_supervised!({CapabilityRegistry, name: registry}, id: registry)
      :ignore = BuiltinSeeder.start_link([capability_registry: registry] ++ opts)
      CapabilityRegistry.list(registry)
    end

    defp codex_cloud?(tool),
      do: inspect(tool, limit: :infinity, printable_limit: :infinity) =~ @codex_cloud
  end

  defp install_dev_local_sidecar(home, target) do
    bin_dir =
      Path.join([home, "dev-plugins", "computer_use_sidecar", "bin", target])

    File.mkdir_p!(bin_dir)
    binary = Path.join(bin_dir, "compux")
    File.write!(binary, "#!/bin/sh\n")
    File.chmod!(binary, 0o755)
    binary
  end
end
