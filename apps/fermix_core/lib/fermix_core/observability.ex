defmodule FermixCore.Observability do
  @moduledoc """
  Reports the daemon's trace exporter readiness — from inside the daemon process.
  The exporter sends traces to Opik, Arize Phoenix or both, each with its own
  switch; the report lists every enabled destination with its address and
  project.

  Whether export is enabled is the exporter's own answer
  (`FermixOpik.destinations/0` is non-empty), so a destination switched on in
  app config reads as on. The env switches are read only when the exporter is
  not loaded, to tell a missing exporter (`:enabled_missing_app`) from export
  that is off.

  The exporter (`fermix_opik`) is the in-umbrella `apps/fermix_opik` app, bundled
  into every dev/prod build and absent only from the test build (`only: [:dev,
  :prod]`). This module still never references it at compile time — the probes
  dynamic-dispatch and degrade to "not loaded" — so it also compiles cleanly in
  the exporter-less test build.

  It must run in the daemon process. The env vars, loaded modules, and attached
  telemetry handlers it inspects are per-process state — a `fermix doctor` CLI
  process sees its own shell env and an empty handler table, not the daemon's, so
  the daemon answers this over its control socket rather than the CLI introspecting
  itself.
  """

  # FermixOpik.Reporter (the apps/fermix_opik umbrella app) attaches under this
  # handler id. Probing the telemetry handler table by id confirms the reporter is
  # attached without loading FermixOpik or depending on its internals.
  @opik_handler_id "fermix-opik-reporter"
  @truthy ~w(1 true TRUE yes y)
  # One env switch per destination, read only when the exporter is not loaded.
  @switches ~w(FERMIX_OPIK_ENABLED FERMIX_ARIZE_PHOENIX_ENABLED)

  @type status :: :disabled | :enabled_missing_app | :enabled_not_attached | :enabled_ready

  @type destination :: %{name: atom(), base_url: String.t(), project: String.t()}

  @type report :: %{
          status: status(),
          enabled: boolean(),
          loaded: boolean(),
          attached: boolean(),
          destinations: [destination()]
        }

  @doc """
  Build the readiness report. Probes default to the real (dynamic-dispatch)
  implementations; tests inject `:switch_set?`, `:loaded?`, `:attached?`, and
  `:destinations` to exercise every state without a bundled exporter.
  """
  @spec report(keyword()) :: report()
  def report(opts \\ []) when is_list(opts) do
    switch_set? = Keyword.get(opts, :switch_set?, &default_switch_set?/0)
    loaded? = Keyword.get(opts, :loaded?, &default_loaded?/0)
    attached? = Keyword.get(opts, :attached?, &default_attached?/0)
    destinations = Keyword.get(opts, :destinations, &default_destinations/0)

    loaded = loaded?.()
    resolved = if loaded, do: destinations.(), else: []
    enabled = if loaded, do: resolved != [], else: switch_set?.()
    attached = loaded and attached?.()

    %{
      status: status(enabled, loaded, attached),
      enabled: enabled,
      loaded: loaded,
      attached: attached,
      destinations: resolved
    }
  end

  defp status(false, _loaded, _attached), do: :disabled
  defp status(true, false, _attached), do: :enabled_missing_app
  defp status(true, true, false), do: :enabled_not_attached
  defp status(true, true, true), do: :enabled_ready

  defp default_switch_set?, do: Enum.any?(@switches, &(System.get_env(&1) in @truthy))

  defp default_loaded?, do: Code.ensure_loaded?(FermixOpik)

  defp default_attached? do
    [:fermix, :provider, :call]
    |> :telemetry.list_handlers()
    |> Enum.any?(fn handler -> handler.id == @opik_handler_id end)
  end

  # Dynamic dispatch: FermixOpik is not a compile-time dependency in default
  # builds. Only invoked when `loaded` is true, so the module is present. Its
  # answer is the exporter's own switch resolution, env and app config alike.
  defp default_destinations do
    FermixOpik
    |> apply(:destinations, [])
    |> Enum.map(fn destination ->
      %{
        name: destination.name,
        base_url: destination.config.base_url,
        project: destination.project
      }
    end)
  end
end
