import Config

# FermixOpik exports Fermix's telemetry as traces to Opik, Arize Phoenix, or
# both. Each destination is disabled by default; set `enabled: true` (or
# FERMIX_OPIK_ENABLED=1) for Opik and `arize_phoenix_enabled: true` (or
# FERMIX_ARIZE_PHOENIX_ENABLED=1) for Arize Phoenix. `project_name` is Opik's
# project and Phoenix's default one. These values mirror the code defaults in
# `FermixOpik`, so inside the Fermix release — where this per-app config is NOT
# loaded, only Fermix's umbrella config is — the exporter resolves the same
# settings from env + those defaults (see FermixOpik moduledoc).
config :fermix_opik,
  enabled: false,
  arize_phoenix_enabled: false,
  base_url: "http://localhost:5173/api",
  project_name: "fermix",
  api_key: nil,
  workspace: nil,
  trace_ttl_ms: 120_000,
  max_queue: 500
