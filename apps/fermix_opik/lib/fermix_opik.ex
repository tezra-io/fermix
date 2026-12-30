defmodule FermixOpik do
  @moduledoc """
  Exports Fermix's telemetry as traces, for trace inspection, cost tracking and
  evaluation, to Opik, to Arize Phoenix, or to both.

  When a destination is enabled, `FermixOpik.Application` starts one `Sender` per
  enabled destination and one `Aggregator`, and attaches `FermixOpik.Reporter` to
  Fermix's telemetry. Every main agent turn — including the subagents it
  delegates to and the tools they call — and every scheduled job run is
  reassembled once into one closed trace, which every enabled destination
  receives independently (Opik and Phoenix both compute cost from token usage).
  Prompt/response bodies appear only if Fermix is run with content capture on
  (`FERMIX_TRACE_CONTENT=1`).

  Each destination has its own switch: `FERMIX_OPIK_ENABLED` and
  `FERMIX_ARIZE_PHOENIX_ENABLED`. Opik's settings live under `:fermix_opik` (see
  `config/config.exs`) with `FERMIX_OPIK_*` env vars overriding at runtime;
  Phoenix reads `FERMIX_ARIZE_PHOENIX_BASE_URL` and
  `FERMIX_ARIZE_PHOENIX_PROJECT`, and its project defaults to the exporter's
  project name (`:project_name`).
  """

  # Env vars are read directly (not just via config) because when this app runs
  # inside the Fermix release, the plugin's own runtime.exs does not execute —
  # only Fermix's does. Reading env here keeps it switchable with nothing more
  # than `FERMIX_OPIK_ENABLED=1` or `FERMIX_ARIZE_PHOENIX_ENABLED=1`, no edit to
  # Fermix's config needed.

  # Trace export is a dev/prod observability surface — it must never run under
  # :test. In the umbrella, `mix test` boots `fermix_opik` as a sibling app, so
  # without this gate a developer with either switch exported in their shell
  # (for the dev daemon / eval skill) would attach the global telemetry reporter
  # during the test run and POST every test's telemetry as empty traces. This is
  # the runtime half of the `only: [:dev, :prod]` dep gating in
  # fermix_core/mix.exs; a switch alone must not turn export on in test. Captured
  # at compile time so it stays release-safe (Mix is unavailable at runtime in a
  # release).
  @compiled_env Mix.env()

  @truthy ["1", "true", "TRUE", "yes", "y"]
  @falsy ["0", "false", "FALSE", "no", "n"]

  @arize_phoenix_base_url "http://localhost:6006"
  # Phoenix takes a project name as a URL path segment and refuses one holding
  # any of these.
  @arize_phoenix_forbidden ["/", "?", "#"]

  @destination_names %{"opik" => :opik, "arize_phoenix" => :arize_phoenix}

  @type destination_name :: :opik | :arize_phoenix

  @type destination :: %{
          name: destination_name(),
          label: String.t(),
          client: module(),
          config: map(),
          project: String.t()
        }

  @doc """
  Whether the exporter should run: the dev/prod environment gate AND at least
  one destination's switch.

  Always `false` under `:test`, regardless of the switches.
  """
  @spec enabled?() :: boolean()
  def enabled?, do: destinations() != []

  @doc """
  The destinations traces are sent to: the switched-on ones, in a fixed order
  (Opik, then Arize Phoenix). Always empty under `:test`.

  Raises `ArgumentError` when a switched-on destination's settings are invalid.
  """
  @spec destinations() :: [destination()]
  def destinations do
    if @compiled_env == :test, do: [], else: configured_destinations()
  end

  @doc """
  The destinations the switches name, each resolved by `destination!/1`. Not
  gated by environment — `destinations/0` is the run decision.
  """
  @spec configured_destinations() :: [destination()]
  def configured_destinations do
    switches = [
      opik: enabled_by_flag?(),
      arize_phoenix: flag?("FERMIX_ARIZE_PHOENIX_ENABLED", :arize_phoenix_enabled)
    ]

    for {name, true} <- switches, do: destination!(name)
  end

  @doc """
  Resolve one destination: its human label, client, client config and project.

  `name` is `:opik` or `:arize_phoenix`, or the same name as a string (a mix
  task's `--destination`). `overrides` takes `base_url:` and `project:`; a `nil`
  override is no override. Each setting is the override, else the env var, else
  the default:

    * Opik: `FERMIX_OPIK_BASE_URL` / `FERMIX_OPIK_PROJECT`, then the app config
      (`:base_url` / `:project_name`), then `http://localhost:5173/api` /
      `fermix`. The API key and workspace come from `FERMIX_OPIK_API_KEY` /
      `FERMIX_OPIK_WORKSPACE`, else the app config.
    * Arize Phoenix: `FERMIX_ARIZE_PHOENIX_BASE_URL` /
      `FERMIX_ARIZE_PHOENIX_PROJECT`, then `http://localhost:6006` / the
      exporter's project name (`:project_name`, never `FERMIX_OPIK_PROJECT`).

  Raises `ArgumentError` for an unknown name or override key, and for a Phoenix
  project name Phoenix cannot take.
  """
  @spec destination!(destination_name() | String.t(), keyword()) :: destination()
  def destination!(name, overrides \\ [])

  def destination!(name, overrides) when is_binary(name) do
    case Map.fetch(@destination_names, name) do
      {:ok, parsed} ->
        destination!(parsed, overrides)

      :error ->
        raise ArgumentError,
              "unknown trace destination #{inspect(name)}: use opik or arize_phoenix"
    end
  end

  def destination!(:opik, overrides) when is_list(overrides) do
    overrides = Keyword.validate!(overrides, [:base_url, :project])
    config = client_config()

    %{
      name: :opik,
      label: "Opik",
      client: FermixOpik.Client,
      config: %{config | base_url: overrides[:base_url] || config.base_url},
      project: overrides[:project] || project_name()
    }
  end

  def destination!(:arize_phoenix, overrides) when is_list(overrides) do
    overrides = Keyword.validate!(overrides, [:base_url, :project])

    project =
      overrides[:project] || env("FERMIX_ARIZE_PHOENIX_PROJECT") ||
        Application.get_env(:fermix_opik, :project_name, "fermix")

    config = %{
      base_url:
        overrides[:base_url] || env("FERMIX_ARIZE_PHOENIX_BASE_URL") || @arize_phoenix_base_url,
      project: validate_arize_phoenix_project!(project)
    }

    %{
      name: :arize_phoenix,
      label: "Arize Phoenix",
      client: FermixOpik.ArizePhoenix.Client,
      config: config,
      project: config.project
    }
  end

  @doc """
  Opik's env-var-over-config switch (env `FERMIX_OPIK_ENABLED`, else the
  `:enabled` config). Not gated by environment — `enabled?/0` is the real run
  decision.
  """
  @spec enabled_by_flag?() :: boolean()
  def enabled_by_flag?, do: flag?("FERMIX_OPIK_ENABLED", :enabled)

  @doc "The resolved Opik client config (base_url + optional cloud auth)."
  @spec client_config() :: map()
  def client_config do
    %{
      base_url:
        env("FERMIX_OPIK_BASE_URL") ||
          Application.get_env(:fermix_opik, :base_url, "http://localhost:5173/api"),
      api_key: env("FERMIX_OPIK_API_KEY") || Application.get_env(:fermix_opik, :api_key),
      workspace: env("FERMIX_OPIK_WORKSPACE") || Application.get_env(:fermix_opik, :workspace)
    }
  end

  @doc "The Opik project traces are written to (env `FERMIX_OPIK_PROJECT`, else config)."
  @spec project_name() :: String.t()
  def project_name do
    env("FERMIX_OPIK_PROJECT") || Application.get_env(:fermix_opik, :project_name, "fermix")
  end

  defp validate_arize_phoenix_project!(project) when is_binary(project) do
    if project == "" or String.contains?(project, @arize_phoenix_forbidden) do
      raise ArgumentError,
            "Arize Phoenix project name #{inspect(project)} is invalid: it cannot be empty " <>
              "and cannot contain /, ? or #. Set FERMIX_ARIZE_PHOENIX_PROJECT to a plain name."
    end

    project
  end

  defp flag?(env_name, config_key) do
    case System.get_env(env_name) do
      truthy when truthy in @truthy -> true
      falsy when falsy in @falsy -> false
      _unset -> Application.get_env(:fermix_opik, config_key, false) == true
    end
  end

  defp env(name) do
    case System.get_env(name) do
      nil -> nil
      "" -> nil
      value -> value
    end
  end
end
