defmodule FermixCore.Setup.SettingsRegistry do
  @moduledoc """
  Every table the settings files (`config.toml` and `machine.toml`) may hold,
  with the keys it takes: the one registry `Setup.SettingsGeneration` reads
  to tell a setting this build knows from one a newer Fermix wrote.

  It copies no list. Each section's own module says its keys (the list its
  validator refuses an unknown key by, where it has one), and this collects
  them. `"*"` in a table's path stands for any name (a provider's, a cue
  source's, a sandbox command's), and `:any` marks a table whose own reader
  owns every key and table beneath it (the MCP servers, OAuth clients,
  plugin secrets). The two files share the registry: a table either file may
  hold is known in both, and `MachineFile` decides which file each key is
  read from.

  `settings_generation_test.exs` holds this against a checked-in copy beside
  the settings generation, so a key added or removed without raising the
  generation fails there.
  """

  alias FermixCore.Accessories.Config, as: AccessoriesConfig
  alias FermixCore.Browser.Config, as: BrowserConfig
  alias FermixCore.ComputerHistory.Config, as: ComputerHistoryConfig
  alias FermixCore.Computers.Switches
  alias FermixCore.ComputerUse.Config, as: ComputerUseConfig
  alias FermixCore.Cues.Config, as: CuesConfig
  alias FermixCore.Harness.Config, as: HarnessConfig
  alias FermixCore.Home.Role
  alias FermixCore.Home.Snapshot.Config, as: SnapshotConfig
  alias FermixCore.Memory.CompactionConfig
  alias FermixCore.Net.Egress
  alias FermixCore.OpenLoops.Config, as: OpenLoopsConfig
  alias FermixCore.PhoneCalls.Config, as: PhoneCallsConfig
  alias FermixCore.Providers.Descriptor
  alias FermixCore.Realtime.Config, as: RealtimeConfig
  alias FermixCore.Sandbox.Config, as: SandboxConfig
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Setup.SettingsGeneration
  alias FermixCore.SkillCuration.Config, as: SkillCurationConfig
  alias FermixCore.Tools.PlaceSearch.Config, as: PlaceSearchConfig

  @type keys :: [String.t()] | :any
  @type t :: %{[String.t()] => keys()}

  @doc "Every table path, split at its dots, with the keys it takes."
  @spec tables() :: t()
  def tables do
    [modules(), providers(), sandbox(), stamp(), ConfigStore.settings_keys()]
    |> Enum.reduce(%{}, &Map.merge(&2, &1, fn _path, a, b -> union(a, b) end))
    |> Map.new(fn {path, keys} -> {String.split(path, "."), strings(keys)} end)
  end

  defp modules do
    %{
      "fermix_core.engine" => Role.config_keys(),
      "fermix_core.snapshots" => SnapshotConfig.config_keys(),
      "fermix_core.compaction" => CompactionConfig.config_keys(),
      "fermix_core.network" => Egress.config_keys(),
      "fermix_core.harness" => HarnessConfig.config_keys() ++ HarnessConfig.machine_keys(),
      "fermix_core.browser" => BrowserConfig.config_keys(),
      "fermix_core.skill_curation" => SkillCurationConfig.config_keys(),
      "fermix_core.open_loops" => OpenLoopsConfig.config_keys(),
      "fermix_core.cues" => CuesConfig.config_keys(),
      "fermix_core.cues.sources.*" => CuesConfig.source_keys(),
      "fermix_core.cues.mandates.*" => CuesConfig.mandate_keys(),
      "fermix_core.cues.mandates.*.pin_args" => :any,
      "fermix_core.realtime" => RealtimeConfig.config_keys(),
      "fermix_core.phone_calls" => PhoneCallsConfig.config_keys(),
      "fermix_core.computer_use" => ComputerUseConfig.config_keys(),
      "fermix_core.computer_history" => ComputerHistoryConfig.accepted_keys(),
      "fermix_core.computer" => Switches.config_keys(),
      "fermix_core.tools.place_search" => PlaceSearchConfig.config_keys(),
      "fermix_channels.accessories" => AccessoriesConfig.config_keys()
    }
  end

  defp providers do
    Map.new(Descriptor.all(), fn descriptor ->
      {"fermix_core.providers.#{descriptor.id}",
       descriptor.config_keys ++ descriptor.retired_config_keys}
    end)
  end

  defp sandbox do
    %{
      "sandbox" => SandboxConfig.config_keys(:sandbox),
      "sandbox.env" => SandboxConfig.config_keys(:env),
      "sandbox.env.*" => SandboxConfig.config_keys(:source),
      "sandbox.env.sources.*" => SandboxConfig.config_keys(:source),
      "sandbox.commands" => SandboxConfig.config_keys(:commands),
      "sandbox.commands.*" => SandboxConfig.config_keys(:command),
      "sandbox.commands.explicit.*" => SandboxConfig.config_keys(:command)
    }
  end

  defp stamp, do: Map.new([SettingsGeneration.stamp_table()])

  defp union(:any, _keys), do: :any
  defp union(_keys, :any), do: :any
  defp union(a, b), do: a ++ b

  defp strings(:any), do: :any
  defp strings(keys), do: keys |> Enum.map(&to_string/1) |> Enum.uniq() |> Enum.sort()
end
