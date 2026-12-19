defmodule FermixCore.Trace.RetentionConfig do
  @moduledoc """
  `[fermix_core.trace_retention]` config: the owner's switch to keep every
  trace.

  One key: `keep_all` (default false). Off, `FermixCore.Trace` holds the store
  to the bounds `FermixCore.Trace.Retention.limits/0` states; on, a retention
  pass removes nothing, and on an Always On server that includes the bodies
  files it otherwise removes after about a day. The bounds themselves stay
  internal constants. Trace reads the switch at every pass, so it needs no
  restart.

  The application environment key is `:trace_retention`, not `:trace`: the
  compile-time config pins `:trace` (Trace's folder), and the boot hydrates
  this key from the settings file. There is no compile-time baseline: the
  persisted TOML section is the complete intended state and the config store
  applies it replace-style, so `normalize/1` emits only keys that are actually
  present.
  """

  @config_keys [:keep_all]

  @doc """
  Canonical list of allowed `[fermix_core.trace_retention]` keys, used by the
  config store to reject typo'd keys at the parse boundary.
  """
  @spec config_keys() :: [atom()]
  def config_keys, do: @config_keys

  @type t :: keyword()

  @spec normalize(nil | map() | keyword()) :: t()
  def normalize(nil), do: []

  def normalize(config) when is_map(config) or is_list(config) do
    case lookup(config, "keep_all", :keep_all) do
      nil -> []
      value -> [keep_all: keep_all!(value)]
    end
  end

  @doc """
  Whether the owner chose to keep every trace. Only `keep_all: true` keeps;
  an absent key is the store's bounds.
  """
  @spec keep_all?(t()) :: boolean()
  def keep_all?(config \\ Application.get_env(:fermix_core, :trace_retention, []))
      when is_list(config) do
    Keyword.get(config, :keep_all, false) == true
  end

  defp keep_all!(value) when is_boolean(value), do: value

  defp keep_all!(value) do
    raise ArgumentError,
          "invalid trace_retention.keep_all #{inspect(value)}; expected boolean true or false"
  end

  defp lookup(config, string_key, atom_key) when is_map(config) do
    Map.get(config, string_key, Map.get(config, atom_key))
  end

  defp lookup(config, _string_key, atom_key) when is_list(config) do
    Keyword.get(config, atom_key)
  end
end
