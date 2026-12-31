defmodule FermixCore.Setup.SettingsRegistry do
  @moduledoc """
  Every table each settings file (`config.toml` and `machine.toml`) may hold,
  with the keys it takes there: the one registry `Setup.SettingsGeneration`
  reads to tell a setting this build knows from one a newer Fermix wrote.

  It copies no list. Each section's own module says its keys (the list its
  validator refuses an unknown key by, where it has one), and this collects
  them. `"*"` in a table's path stands for any name (a provider's, a cue
  source's, a sandbox command's), and `:any` marks a table whose own reader
  owns every key and table beneath it (the MCP servers, OAuth clients,
  plugin secrets). Each file has its own, split as `MachineFile` places the
  settings (`MachineFile.placement/0`): `machine.toml` holds the tables it
  holds whole, the keys of a home table it holds (with that table's retired
  keys, which either file may still carry) and the stamp, and `config.toml`
  every other table and key. A key moved from one file to the other moves
  both. Beside the keys, `guards/1` holds the values each guard that stops
  the boot accepts (`ConfigStore.settings_guards/0`), so a newer file's value
  this build would refuse is left out as an unknown key is, with the keys
  its guard withholds beside it, and `requires/1` what an engine that does
  not know a key must do (`ConfigStore.settings_requires/0`).

  `settings_generation_test.exs` holds this against a checked-in copy beside
  the settings generation, so a key, or a value a guard accepts, added or
  removed without raising the generation fails there.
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
  alias FermixCore.Setup.MachineFile
  alias FermixCore.Setup.SettingsGeneration
  alias FermixCore.SkillCuration.Config, as: SkillCurationConfig
  alias FermixCore.Tools.PlaceSearch.Config, as: PlaceSearchConfig
  alias FermixCore.Trace.RetentionConfig, as: TraceRetentionConfig

  @files ~w(config.toml machine.toml)

  @type keys :: [String.t()] | :any
  @type t :: %{[String.t()] => keys()}

  @doc "The settings files, each with a registry of its own."
  @spec files() :: [String.t(), ...]
  def files, do: @files

  @doc "Every table path `file` may hold, split at its dots, with the keys it takes there."
  @spec tables(String.t()) :: t()
  def tables(file) when file in @files do
    [modules(), providers(), sandbox(), stamp(), ConfigStore.settings_keys()]
    |> Enum.reduce(%{}, &Map.merge(&2, &1, fn _path, a, b -> union(a, b) end))
    |> Map.new(fn {path, keys} -> {path, strings(keys)} end)
    |> placed(file, MachineFile.placement())
    |> Map.new(fn {path, keys} -> {String.split(path, "."), keys} end)
  end

  @doc """
  The guards on `file`'s values (`ConfigStore.settings_guards/0`), by table
  path, each whose keys and switches the file holds: a value outside its
  domain in a newer file is left out as an unknown key is, with every key
  the guard withholds beside it, and its switches turned off.
  """
  @spec guards(String.t()) :: SettingsGeneration.guards()
  def guards(file) when file in @files do
    tables = tables(file)

    for {table, table_guards} <- ConfigStore.settings_guards(),
        path = String.split(table, "."),
        keys = Map.get(tables, path),
        is_list(keys),
        held = for(guard <- table_guards, held?(guard, keys), do: guard_strings(guard)),
        held != [],
        into: %{},
        do: {path, Enum.sort_by(held, &{elem(&1, 0), elem(&1, 1)})}
  end

  @doc """
  What an engine that does not know a key of `file` must do when the file
  holds it (`ConfigStore.settings_requires/0`), by table path, each
  declaration whose key, and switch, a table of the file holds: every write
  records each such key the file holds (`SettingsGeneration.carried/5`).
  """
  @spec requires(String.t()) :: SettingsGeneration.requires()
  def requires(file) when file in @files do
    tables = tables(file)

    for {table, keys} <- ConfigStore.settings_requires(),
        path = String.split(table, "."),
        held = Map.filter(keys, &declared?(&1, path, tables)),
        held != %{},
        into: %{},
        do: {path, held}
  end

  defp declared?({key, {action, _values}}, path, tables) do
    named = [key | for({:off, switch} <- [action], do: switch)]

    Enum.any?(tables, fn {table, keys} ->
      is_list(keys) and same_table?(path, table) and Enum.all?(named, &(&1 in keys))
    end)
  end

  # Whether two table paths name one table, `"*"` in either matching any name.
  defp same_table?(a, b),
    do:
      length(a) == length(b) and
        Enum.all?(Enum.zip(a, b), fn {x, y} -> x == y or "*" in [x, y] end)

  defp held?({withholds, domains}, keys), do: held?({withholds, domains, %{}}, keys)

  defp held?({withholds, domains, action}, keys) do
    named = withheld_keys(withholds) ++ Map.keys(domains) ++ switches(action)
    Enum.all?(named, &(to_string(&1) in keys))
  end

  defp switches(:refuse), do: []
  defp switches(off), do: Map.keys(off)

  defp withheld_keys(:table), do: []
  defp withheld_keys(keys), do: keys

  defp guard_strings({withholds, domains}),
    do:
      {withheld_strings(withholds),
       Map.new(domains, fn {key, domain} -> {to_string(key), domain_sorted(domain)} end)}

  defp guard_strings({withholds, domains, action}) do
    {withholds, domains} = guard_strings({withholds, domains})
    {withholds, domains, action_strings(action)}
  end

  defp action_strings(:refuse), do: :refuse
  defp action_strings(off), do: Map.new(off, fn {key, value} -> {to_string(key), value} end)

  defp withheld_strings(:table), do: :table
  defp withheld_strings(keys), do: strings(keys)

  defp domain_sorted(:any), do: :any
  defp domain_sorted({:each, domain}), do: {:each, domain_sorted(domain)}

  defp domain_sorted({:by, key, default, domains}),
    do:
      {:by, key, default,
       Map.new(domains, fn {value, domain} -> {value, domain_sorted(domain)} end)}

  defp domain_sorted({kind, accepted}), do: {kind, accepted |> Enum.uniq() |> Enum.sort()}

  # `config.toml`: every table but those the machine file holds whole, and no
  # key the machine file holds alone; a table left with none is not its own.
  defp placed(all, "config.toml", %{tables: whole, keys: keys}) do
    for {path, names} = entry <- all,
        not under?(entry, whole),
        kept = home_keys(names, for({^path, key} <- keys, do: key)),
        kept != [],
        into: %{},
        do: {path, kept}
  end

  # `machine.toml`: the tables it holds whole, the keys it holds of a home
  # table with that table's retired keys, and the stamp.
  defp placed(all, "machine.toml", %{tables: whole, keys: keys, copied: copied}) do
    held =
      (keys ++ copied)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Map.new(fn {table, names} -> {table, strings(names ++ retired(table))} end)

    all
    |> Map.filter(&under?(&1, whole))
    |> Map.merge(held)
    |> Map.merge(Map.new(stamp(), fn {path, names} -> {path, strings(names)} end))
  end

  defp home_keys(:any, _machine), do: :any
  defp home_keys(names, machine), do: names -- machine

  defp under?({path, _keys}, tables),
    do: Enum.any?(tables, &(path == &1 or String.starts_with?(path, &1 <> ".")))

  # The keys a home table still accepts in either file and no longer reads.
  defp retired("fermix_core.computer_history"), do: ComputerHistoryConfig.retired_keys()
  defp retired("fermix_core.harness"), do: HarnessConfig.retired_keys("machine.toml")
  defp retired(_table), do: []

  defp modules do
    %{
      "fermix_core.engine" => Role.config_keys(),
      "fermix_core.snapshots" => SnapshotConfig.config_keys(),
      "fermix_core.compaction" => CompactionConfig.config_keys(),
      "fermix_core.network" => Egress.config_keys(),
      "fermix_core.harness" => HarnessConfig.accepted_keys() ++ HarnessConfig.machine_keys(),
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
      "fermix_core.trace_retention" => TraceRetentionConfig.config_keys(),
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
