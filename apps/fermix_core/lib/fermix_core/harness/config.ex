defmodule FermixCore.Harness.Config do
  @moduledoc """
  Typed accessors and validation for the coding-harness settings block
  (`[fermix_core.harness]`).

  Modeled on `FermixCore.Memory.CompactionConfig`: defaults live as module
  attributes, `normalize/1` builds a keyword of only the present keys — each
  value passed through a fail-loud validator that names the offending key and
  value — and one reader function per key reads the runtime keyword (defaulting
  to `Application.get_env(:fermix_core, :harness, [])`).

  There is no `config.exs` baseline for this section: the daemon runs without
  the harness by default (`enabled` defaults `true` per the design, but the
  feature only advertises when a vendor binary is also present). So the persisted
  TOML is the sole source and `Setup.ConfigStore` applies it replace-style.

  Numeric bounds fail loud on invalid input. Counters, sizes, and durations that
  would break the feature at zero (`max_active`, timeouts, byte/size caps,
  delivery counts) require a positive integer; `max_framing_errors`
  and `min_free_gb` are non-negative because zero is a coherent setting
  (zero framing tolerance; no free-space floor).

  **Split by key (M98 D5).** The table is in both settings files. Whether
  chat may delegate (`approved`), where Codex and Claude Code keep
  their sign-ins (`codex_home`, `claude_config_dir`) and whether a Claude Code
  session in a terminal asks Fermix for an approval too
  (`claude_terminal_requests`, turned on and off by
  `Coding.Executor.ClaudeTerminalSwitch` alone) are this computer's own, in its
  `machine.toml` (`Setup.MachineFile`), which no move or backup carries; every
  other key, the default agent among them, is the home's, in `config.toml`.
  But for `approved` each is a harness's own, and it says which it has
  (`c:FermixCore.Coding.Harness.settings/0`).
  Application environment holds both under one key, and
  `machine_keyword/1` and `home_keyword/1` split it back for the two files. But
  for `claude_terminal_requests`, which no reader here has: the switch's file is
  its one copy, since a save applies the snapshot it was built on, and that may
  be older than the switch's last write (`Setup.ConfigStore.save_snapshot/2`).
  The machine file's table always holds `approved`, written even when off:
  it is how a boot knows this computer's keys were taken from `config.toml`.
  A file may still hold a retired key (`retired_keys/1`): it is read past,
  named once (`retired_notices/2`) and never written back.
  """

  alias FermixCore.Coding.Harnesses
  alias FermixCore.Setup.SettingsGeneration

  @type t :: keyword()

  @default_enabled true
  @default_approved false
  @default_default_vendor nil
  @default_max_active 2
  @default_default_timeout_minutes 30
  @default_inactivity_minutes 10
  @default_prompt_argv_max_kb 200
  @default_max_event_bytes 1_048_576
  @default_max_framing_errors 20
  @default_max_run_artifact_mb 64
  @default_artifact_quota_gb 5
  @default_min_free_gb 2
  @default_artifact_retention_days 30
  @default_delivery_max_attempts 20
  @default_delivery_max_age_hours 24

  # Every key but the harnesses' own (`Harnesses.settings/0`).
  @shared_keys [
    :enabled,
    :approved,
    :default_vendor,
    :max_active,
    :default_timeout_minutes,
    :inactivity_minutes,
    :prompt_argv_max_kb,
    :max_event_bytes,
    :max_framing_errors,
    :max_run_artifact_mb,
    :artifact_quota_gb,
    :min_free_gb,
    :artifact_retention_days,
    :delivery_max_attempts,
    :delivery_max_age_hours
  ]

  # Keys an earlier engine wrote, by the file that holds them, each with the
  # sentence that names it.
  @retired %{
    "machine.toml" => %{
      code_briefs:
        "machine.toml [fermix_core.harness] code_briefs is retired: each project keeps its " <>
          "sessions' recaps, switched off in its menu in the app, so the key is ignored"
    },
    "config.toml" =>
      Map.new([:cloud_enabled, :cloud_poll_seconds, :cloud_poll_max_minutes], fn key ->
        {key,
         "config.toml [fermix_core.harness] #{key} is retired: the chat tool that sent a task " <>
           "to the cloud is removed, so the key is ignored, and the next settings save writes " <>
           "the file without it."}
      end)
  }

  @non_negative_int_keys [:max_framing_errors, :min_free_gb]

  @positive_int_keys [
    :max_active,
    :default_timeout_minutes,
    :inactivity_minutes,
    :prompt_argv_max_kb,
    :max_event_bytes,
    :max_run_artifact_mb,
    :artifact_quota_gb,
    :artifact_retention_days,
    :delivery_max_attempts,
    :delivery_max_age_hours
  ]

  @doc "Canonical list of the `[fermix_core.harness]` keys a build reads."
  @spec config_keys() :: [atom()]
  def config_keys, do: @shared_keys ++ Keyword.keys(Harnesses.settings())

  @doc """
  The keys `config.toml`'s table may hold: the ones a build reads, and the
  retired ones. The config store rejects any other at the parse boundary.
  """
  @spec accepted_keys() :: [atom()]
  def accepted_keys, do: config_keys() ++ retired_keys("config.toml")

  @doc """
  The guard on the section's values (`Setup.ConfigStore.settings_guards/0`):
  a newer file's `default_vendor` this build does not know is withheld, and
  the section runs with `enabled = false`, since without it a run naming no
  agent would go to whichever one is ready, one the file did not choose.
  """
  @spec settings_guards() :: %{String.t() => [SettingsGeneration.guard()]}
  def settings_guards do
    %{
      "fermix_core.harness" => [
        {["default_vendor"], %{"default_vendor" => {:exact, Harnesses.names()}},
         %{"enabled" => false}}
      ]
    }
  end

  @doc "The keys that are this computer's own, in its `machine.toml`, in the order it writes them."
  @spec machine_keys() :: [atom(), ...]
  def machine_keys, do: [:approved | Keyword.keys(Harnesses.settings())]

  @doc """
  The keys that a harness's own process writes in the machine file, and nothing else: that
  file is the one copy of what each says.
  """
  @spec switch_keys() :: [atom()]
  def switch_keys, do: for({key, :switch} <- Harnesses.settings(), do: key)

  @doc """
  This computer's keys of a block (`normalize/1`'s shape), as its machine file
  holds them: `approved` always, `false` when the block does not set it, then
  each other one the block sets.
  """
  @spec machine_keyword(t()) :: t()
  def machine_keyword(block) when is_list(block) do
    for key <- machine_keys(), key == :approved or Keyword.has_key?(block, key) do
      {key, Keyword.get(block, key, @default_approved)}
    end
  end

  @doc """
  The block of a new home (`Setup.ConfigStore.new_home?/1`): chat and
  jobs may start coding agents (`approved?/1`), by the owner's decision of
  2026-12-29. The setup page and the apps show it so, and the home's first save
  writes it into its machine file, so a later change of this default changes no home
  that was set up before.
  """
  @spec new_home() :: t()
  def new_home, do: [approved: true]

  @doc "The home's keys of a block (`normalize/1`'s shape), as `config.toml` holds them."
  @spec home_keyword(t()) :: t()
  def home_keyword(block) when is_list(block), do: Keyword.drop(block, machine_keys())

  @doc """
  Checks the machine file's own `[fermix_core.harness]` (`table`, decoded, nil
  when absent): it holds only this computer's keys. Raises `ArgumentError`
  naming `machine.toml` for any other, which nothing would read there. Its
  values are read with the rest of the settings (`Setup.MachineFile.join/2`).
  """
  @spec machine_file!(nil | map()) :: :ok
  def machine_file!(nil), do: :ok

  def machine_file!(table) when is_map(table) do
    allowed = Enum.map(machine_keys() ++ retired_keys("machine.toml"), &Atom.to_string/1)

    case table |> Map.keys() |> Enum.map(&to_string/1) |> Enum.reject(&(&1 in allowed)) do
      [] ->
        :ok

      unknown ->
        {keys, [last]} = Enum.split(machine_keys(), -1)

        raise ArgumentError,
              "machine.toml [fermix_core.harness] has unknown key(s): " <>
                "#{unknown |> Enum.sort() |> Enum.join(", ")}. It takes this computer's " <>
                "#{Enum.join(keys, ", ")} and #{last}; the rest are in config.toml."
    end
  end

  @doc "The keys the settings file `file` may still hold and no build reads."
  @spec retired_keys(String.t()) :: [atom()]
  def retired_keys(file) when is_map_key(@retired, file), do: Map.keys(@retired[file])

  @doc "The sentence for each retired key that `file`'s own table (`table`, decoded) carries."
  @spec retired_notices(String.t(), nil | map()) :: [String.t()]
  def retired_notices(file, nil) when is_map_key(@retired, file), do: []

  def retired_notices(file, table) when is_map_key(@retired, file) and is_map(table) do
    for {key, sentence} <- @retired[file], is_map_key(table, Atom.to_string(key)), do: sentence
  end

  @spec normalize(nil | map() | keyword()) :: t()
  def normalize(nil), do: []

  def normalize(config) when is_map(config) or is_list(config) do
    Enum.reduce(config_keys(), [], fn key, acc ->
      put_if_present(acc, key, normalize_value(key, lookup(config, Atom.to_string(key), key)))
    end)
  end

  @spec enabled?(t()) :: boolean()
  def enabled?(config \\ Application.get_env(:fermix_core, :harness, [])) do
    Keyword.get(config, :enabled, @default_enabled)
  end

  @doc """
  Owner consent to launch coding agents on this machine (the first-use gate,
  owner decision 2026-07-21; a setup decision since design §23.3). Independent of
  `enabled?/1`: `enabled` says the feature exists, `approved` says the owner has
  consented on this host. A new home starts with it set (`new_home/0`). Where a
  settings file is and says nothing it is `false`, and until it is set (Setup →
  Coding Harnesses, or this config key) the run tools neither advertise nor execute.
  """
  @spec approved?(t()) :: boolean()
  def approved?(config \\ Application.get_env(:fermix_core, :harness, [])) do
    Keyword.get(config, :approved, @default_approved)
  end

  @doc """
  The harness the owner chose for work that names none, nil where they chose none. It is any
  on the list, so a run tool asks `Harness.Vendors.run_default/1`.
  """
  @spec default_vendor(t()) :: String.t() | nil
  def default_vendor(config \\ Application.get_env(:fermix_core, :harness, [])) do
    Keyword.get(config, :default_vendor, @default_default_vendor)
  end

  @spec max_active(t()) :: pos_integer()
  def max_active(config \\ Application.get_env(:fermix_core, :harness, [])) do
    Keyword.get(config, :max_active, @default_max_active)
  end

  @spec default_timeout_minutes(t()) :: pos_integer()
  def default_timeout_minutes(config \\ Application.get_env(:fermix_core, :harness, [])) do
    Keyword.get(config, :default_timeout_minutes, @default_default_timeout_minutes)
  end

  @spec inactivity_minutes(t()) :: pos_integer()
  def inactivity_minutes(config \\ Application.get_env(:fermix_core, :harness, [])) do
    Keyword.get(config, :inactivity_minutes, @default_inactivity_minutes)
  end

  @spec prompt_argv_max_kb(t()) :: pos_integer()
  def prompt_argv_max_kb(config \\ Application.get_env(:fermix_core, :harness, [])) do
    Keyword.get(config, :prompt_argv_max_kb, @default_prompt_argv_max_kb)
  end

  @spec max_event_bytes(t()) :: pos_integer()
  def max_event_bytes(config \\ Application.get_env(:fermix_core, :harness, [])) do
    Keyword.get(config, :max_event_bytes, @default_max_event_bytes)
  end

  @spec max_framing_errors(t()) :: non_neg_integer()
  def max_framing_errors(config \\ Application.get_env(:fermix_core, :harness, [])) do
    Keyword.get(config, :max_framing_errors, @default_max_framing_errors)
  end

  @spec max_run_artifact_mb(t()) :: pos_integer()
  def max_run_artifact_mb(config \\ Application.get_env(:fermix_core, :harness, [])) do
    Keyword.get(config, :max_run_artifact_mb, @default_max_run_artifact_mb)
  end

  @spec artifact_quota_gb(t()) :: pos_integer()
  def artifact_quota_gb(config \\ Application.get_env(:fermix_core, :harness, [])) do
    Keyword.get(config, :artifact_quota_gb, @default_artifact_quota_gb)
  end

  @spec min_free_gb(t()) :: non_neg_integer()
  def min_free_gb(config \\ Application.get_env(:fermix_core, :harness, [])) do
    Keyword.get(config, :min_free_gb, @default_min_free_gb)
  end

  @spec artifact_retention_days(t()) :: pos_integer()
  def artifact_retention_days(config \\ Application.get_env(:fermix_core, :harness, [])) do
    Keyword.get(config, :artifact_retention_days, @default_artifact_retention_days)
  end

  @spec delivery_max_attempts(t()) :: pos_integer()
  def delivery_max_attempts(config \\ Application.get_env(:fermix_core, :harness, [])) do
    Keyword.get(config, :delivery_max_attempts, @default_delivery_max_attempts)
  end

  @spec delivery_max_age_hours(t()) :: pos_integer()
  def delivery_max_age_hours(config \\ Application.get_env(:fermix_core, :harness, [])) do
    Keyword.get(config, :delivery_max_age_hours, @default_delivery_max_age_hours)
  end

  @doc "What the settings say of `key`, a harness's own (`Harnesses.settings/0`), nil for nothing."
  @spec own(atom(), t()) :: String.t() | boolean() | nil
  def own(key, config \\ Application.get_env(:fermix_core, :harness, [])) when is_atom(key),
    do: Keyword.get(config, key)

  defp normalize_value(_key, nil), do: nil
  defp normalize_value(:enabled, value), do: normalize_enabled(value)
  defp normalize_value(:approved, value), do: normalize_approved(value)
  defp normalize_value(:default_vendor, value), do: normalize_default_vendor(value)

  defp normalize_value(key, value) when key in @non_negative_int_keys,
    do: normalize_non_negative_int(key, value)

  defp normalize_value(key, value) when key in @positive_int_keys,
    do: normalize_positive_int(key, value)

  defp normalize_value(key, value) do
    case Keyword.fetch!(Harnesses.settings(), key) do
      :folder -> normalize_path(key, value)
      :switch -> normalize_switch(key, value)
    end
  end

  defp normalize_enabled(value) when is_boolean(value), do: value

  defp normalize_enabled(value) do
    raise ArgumentError,
          "invalid harness.enabled #{inspect(value)}; expected boolean true or false"
  end

  defp normalize_approved(value) when is_boolean(value), do: value

  defp normalize_approved(value) do
    raise ArgumentError,
          "invalid harness.approved #{inspect(value)}; expected boolean true or false"
  end

  defp normalize_switch(_key, value) when is_boolean(value), do: value

  defp normalize_switch(key, value) do
    raise ArgumentError,
          "invalid harness.#{key} #{inspect(value)}; expected boolean true or false"
  end

  # The list of harnesses, which the settings registry reads too (`settings_guards/0`).
  defp normalize_default_vendor(value) do
    vendor = if is_atom(value), do: Atom.to_string(value), else: value

    if Harnesses.member?(vendor),
      do: vendor,
      else:
        raise(
          ArgumentError,
          "invalid harness.default_vendor #{inspect(value)}; expected " <>
            Enum.map_join(Harnesses.names(), " or ", &inspect/1)
        )
  end

  defp normalize_path(_key, value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_path(key, value) do
    raise ArgumentError, "invalid harness.#{key} #{inspect(value)}; expected a string path"
  end

  defp normalize_positive_int(_key, value) when is_integer(value) and value > 0, do: value

  defp normalize_positive_int(key, value) do
    raise ArgumentError, "invalid harness.#{key} #{inspect(value)}; expected a positive integer"
  end

  defp normalize_non_negative_int(_key, value) when is_integer(value) and value >= 0, do: value

  defp normalize_non_negative_int(key, value) do
    raise ArgumentError,
          "invalid harness.#{key} #{inspect(value)}; expected a non-negative integer"
  end

  defp lookup(config, string_key, atom_key) when is_map(config) do
    Map.get(config, string_key, Map.get(config, atom_key))
  end

  defp lookup(config, _string_key, atom_key) when is_list(config) do
    Keyword.get(config, atom_key)
  end

  defp put_if_present(keyword, _key, nil), do: keyword
  defp put_if_present(keyword, key, value), do: Keyword.put(keyword, key, value)
end
