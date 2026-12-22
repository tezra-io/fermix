defmodule FermixCore.ComputerUse.Config do
  @moduledoc """
  Runtime configuration for the computer-use subsystem — GUI control of the host
  desktop (docs/design/COMPUTER_USE_V2.md).

  Off by default. It drives the real logged-in desktop and is dangerous (ambient
  authority, no rollback, unsolved screenshot prompt-injection). There is no
  `mode` knob: computer-use is host-desktop control only — web automation is the
  separate `browser` tool. A lingering `mode` key in an old config is ignored (it
  self-heals on the next save); the behavior is uniformly the stricter
  attended-origin gate that the removed `browser` mode used to relax.

  The safety posture, `access`, is DERIVED 1:1 from `[sandbox] mode` — there is NO
  separate computer-use posture knob (COMPUTER_USE.md §14): an `open` sandbox is an
  `open` desktop. Three tiers:

    * `:strict`   — look only: read-only actions run; any mutating action is refused
      (the one deterministic floor).
    * `:standard` — acts freely; the agent confirms IRREVERSIBLE actions
      conversationally before doing them (its own judgment — most destructive things).
    * `:open`     — acts autonomously; pauses to confirm ONLY a TRULY dangerous /
      catastrophic action — a HIGHER bar than standard (mass deletion, sending money,
      wiping data), not every little change.

  `access` is set by `current/0` from the live sandbox mode; the computer-use config
  never stores it. The standard/open confirm is a prompt principle (Tools.ComputerUse),
  not a gate; only `:strict` (refuse-all) and the attended-origin gate are hard floors.
  This module is pure config normalization with fail-loud validation.

  `window_planner` is the planner model a window task asks when the matcher
  cannot read a command (M119 section 08): an entry ID of
  `FermixCore.ComputerTask.PlannerModels`, held as a string, or nil for None,
  the default, which is written as no key at all. An ID no release offers any
  more is kept, so it loads and boots and the settings row shows it
  unavailable; whether it can run is decided per task, never here.
  """

  alias FermixCore.Sandbox.Config, as: SandboxConfig

  @type access :: :strict | :standard | :open
  @type courtesy :: :off | :yield

  @type t :: %__MODULE__{
          enabled?: boolean(),
          access: access(),
          display: non_neg_integer(),
          screenshot_after?: boolean(),
          max_actions: pos_integer(),
          max_retained_screenshots: pos_integer(),
          courtesy: courtesy(),
          courtesy_idle_ms: pos_integer(),
          background?: boolean(),
          window_planner: String.t() | nil
        }

  defstruct enabled?: false,
            access: :standard,
            display: 0,
            screenshot_after?: true,
            max_actions: 80,
            max_retained_screenshots: 3,
            courtesy: :yield,
            courtesy_idle_ms: 1_000,
            background?: false,
            window_planner: nil

  @courtesies [:off, :yield]

  # Live keys, in the order `to_keyword/1` writes them. Nothing refuses a key
  # outside this list: the section has persisted keys it no longer honors on
  # every host whose `config.toml` predates their removal, and `brew upgrade`
  # never rewrites that file (see `ConfigStore.normalize_computer_use/1`).
  @config_keys [
    :enabled,
    :display,
    :screenshot_after,
    :max_actions,
    :max_retained_screenshots,
    :courtesy,
    :courtesy_idle_ms,
    :background,
    :window_planner
  ]

  @doc """
  Every `courtesy` the section accepts, as an atom or its string, the one
  list its guard reads (`Setup.ConfigStore.settings_guards/0`).
  """
  @spec courtesies() :: [courtesy(), ...]
  def courtesies, do: @courtesies

  @doc "The keys this section honors; anything else in the file is ignored."
  @spec config_keys() :: [atom()]
  def config_keys, do: @config_keys

  @spec current() :: t()
  def current do
    cu =
      :fermix_core
      |> Application.get_env(:computer_use, [])
      |> normalize()

    # Posture is one knob: mirror the live sandbox mode (strict/standard/open).
    %{cu | access: SandboxConfig.current().mode}
  end

  @spec enabled?() :: boolean()
  def enabled?, do: current().enabled?

  @spec normalize(keyword() | map() | nil) :: t()
  def normalize(nil), do: normalize([])

  def normalize(config) when is_list(config) or is_map(config) do
    cu = %__MODULE__{
      enabled?: bool(config, :enabled, false),
      display: non_neg_int(config, :display, 0),
      screenshot_after?: bool(config, :screenshot_after, true),
      max_actions: positive_int(config, :max_actions, 80),
      max_retained_screenshots: positive_int(config, :max_retained_screenshots, 3),
      courtesy: courtesy(config),
      courtesy_idle_ms: positive_int(config, :courtesy_idle_ms, 1_000),
      background?: bool(config, :background, false),
      window_planner: planner_id(lookup(config, :window_planner))
    }

    validate!(cu)
  end

  @doc """
  Whether the experimental bound-window surface is switched on (M42 slice 5 §1).

  Off by default, and the ONE switch for the whole surface: the `select_target`
  and `release_target` actions, the target parameter, the steering that explains
  them and the doctor row that reports them. Nothing in it is advertised, and
  nothing new runs in the helper, until an operator turns it on — it exists
  because none of it can be qualified without a real screen, a real window and a
  person watching.
  """
  @spec background?() :: boolean()
  def background?, do: current().background?

  @doc """
  Round-trips a normalized config back to the persisted keyword shape (TOML keys
  carry no `?` suffix). Mirrors `FermixCore.Realtime.Config.to_keyword/1`; used by
  `ConfigStore.persistable_snapshot/1` so the section survives save→load→apply.
  """
  @spec to_keyword(t()) :: keyword()
  def to_keyword(%__MODULE__{} = cu) do
    planner = if cu.window_planner, do: [window_planner: cu.window_planner], else: []

    [
      enabled: cu.enabled?,
      display: cu.display,
      screenshot_after: cu.screenshot_after?,
      max_actions: cu.max_actions,
      max_retained_screenshots: cu.max_retained_screenshots,
      # Persist as a string — TOML has no atom type; `courtesy/1` reads it back.
      courtesy: Atom.to_string(cu.courtesy),
      courtesy_idle_ms: cu.courtesy_idle_ms,
      background: cu.background?
    ] ++ planner
  end

  # No cross-field constraints today, so validation is per-field (above). Kept as a
  # normalization seam for any future cross-field rule.
  defp validate!(%__MODULE__{} = cu), do: cu

  defp bool(config, key, default) do
    case lookup(config, key) do
      nil ->
        default

      value when is_boolean(value) ->
        value

      "true" ->
        true

      "false" ->
        false

      value ->
        raise ArgumentError, "computer_use.#{key} must be a boolean, got: #{inspect(value)}"
    end
  end

  # `courtesy` is the coexistence posture (docs/design/COMPUTER_USE_V3_COEXISTENCE.md
  # R0): `:yield` (default) has the agent step aside for a present human; `:off`
  # disables the arbitration. Accepts atom or string (TOML persists it as a string).
  defp courtesy(config) do
    case lookup(config, :courtesy) do
      nil ->
        :yield

      value ->
        Enum.find(@courtesies, &(value in [&1, Atom.to_string(&1)])) ||
          raise ArgumentError,
                "computer_use.courtesy must be :off or :yield, got: #{inspect(value)}"
    end
  end

  # A planner list entry ID: lowercase words joined by underscores. Empty is
  # None, as the settings row's None option sends it.
  defp planner_id(nil), do: nil
  defp planner_id(""), do: nil

  defp planner_id(value) when is_binary(value) do
    if Regex.match?(~r/\A[a-z0-9_]{1,64}\z/, value) do
      value
    else
      raise_planner!(value)
    end
  end

  defp planner_id(value), do: raise_planner!(value)

  defp raise_planner!(value) do
    raise ArgumentError,
          "computer_use.window_planner must be a planner model ID, got: #{inspect(value)}"
  end

  defp positive_int(config, key, default) do
    case lookup(config, key) do
      nil ->
        default

      value when is_integer(value) and value > 0 ->
        value

      value ->
        raise ArgumentError,
              "computer_use.#{key} must be a positive integer, got: #{inspect(value)}"
    end
  end

  defp non_neg_int(config, key, default) do
    case lookup(config, key) do
      nil ->
        default

      value when is_integer(value) and value >= 0 ->
        value

      value ->
        raise ArgumentError,
              "computer_use.#{key} must be a non-negative integer, got: #{inspect(value)}"
    end
  end

  defp lookup(config, key) when is_list(config) do
    case Keyword.fetch(config, key) do
      {:ok, value} -> value
      :error -> keyword_string_value(config, Atom.to_string(key))
    end
  end

  defp lookup(config, key) when is_map(config) do
    case Map.fetch(config, key) do
      {:ok, value} -> value
      :error -> Map.get(config, Atom.to_string(key))
    end
  end

  defp keyword_string_value(config, string_key) do
    Enum.find_value(config, fn
      {^string_key, value} -> value
      _other -> nil
    end)
  end
end
