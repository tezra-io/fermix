defmodule FermixCore.MixProject do
  use Mix.Project

  def project do
    [
      app: :fermix_core,
      version: "0.22.1",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      elixirc_options: [warnings_as_errors: true],
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  # This app is the single owner of the umbrella's shared `test/support`: the
  # stubs land in `fermix_core`'s ebin, and `fermix_channels`/`fermix_web` reach
  # them through their dependency on it. A sibling app repeating this path would
  # compile the same modules a second time. `fermix_web` adds its own
  # `test/support` for its app-local ConnCase, which is a different set.
  defp elixirc_paths(:test), do: ["lib", Path.expand("../../test/support", __DIR__)]
  defp elixirc_paths(_env), do: ["lib"]

  def application do
    [
      extra_applications: [:logger, :crypto],
      mod: {FermixCore.Application, []}
    ]
  end

  defp deps do
    [
      {:burrito, "~> 1.5"},
      {:exqlite, "~> 0.36.0"},
      {:anubis_mcp, "~> 2.0.0"},
      # The pinned macOS FSEvents listener for opted-in local session stores.
      {:file_system, "~> 1.1"},
      {:floki, "~> 0.36"},
      {:jason, "~> 1.4"},
      {:compux, github: "tezra-io/compux", ref: "63ddf2c2fed37fbf64480cc8b1a9687cd2b3e264"},
      # Native kill(2) process-group shim used by the command-sweep (ProcessGroup).
      {:fermix_coding, in_umbrella: true, runtime: false},
      {:fermix_nif, in_umbrella: true},
      # The cue door (M60 §6.7): a loopback Bandit listener with a Plug router,
      # inside `Cues.Supervisor`, so it exists under `--no-web` too.
      {:bandit, "~> 1.10"},
      {:plug, "~> 1.18"},
      # Explicit because FermixCore.Application supervises the shared
      # FermixCore.Finch pool directly (req would only pull it transitively).
      {:finch, "~> 0.25"},
      # Explicit because the remote-MCP rail drives Mint directly
      # (`Capabilities.MCP.Remote.Connection`): it pins the connection to a
      # guard-validated peer and enforces response caps while streaming, neither
      # of which a pooled request/response client can express. Finch would only
      # pull it transitively.
      {:mint, "~> 1.7"},
      # The cue stream's WebSocket (`Cues.Source.Stream.Socket`, M60 §3.6) runs
      # on Mint: it bounds a frame while it arrives and reads with
      # `active: :once`, neither of which WebSockex can express.
      {:mint_web_socket, "~> 1.0"},
      # The terminal QR code `fermix pair` prints for the phone to scan.
      {:qr_code, "~> 3.2"},
      {:req, "~> 0.6.3"},
      # Cue feed sources parse RSS and Atom with a SAX parser that creates no
      # atoms and never resolves a DTD or an external entity (M60 §6.9).
      {:saxy, "~> 1.6"},
      {:telemetry, "~> 1.0"},
      # Reads a Codex `[mcp_servers.<name>]` block an owner pastes or imports
      # (`McpServers.Interchange`). Already in the release through
      # `fermix_channels`; declared here because this app reads it too.
      {:toml_elixir, "~> 3.0"},
      # Compile-time-embedded IANA tz database (no runtime network fetch, unlike
      # :tzdata) so scheduled-job cron timezones resolve in the Burrito binary.
      {:tz, "~> 0.28"},
      {:websockex, "~> 0.4"},
      # Test-only: `Net.Tls` is proved against a live loopback TLS listener, and
      # minting that listener's throwaway certificate needs a cert builder.
      {:x509, "~> 0.9", only: :test}
    ] ++ opik_dep()
  end

  # Observability exporter (Opik, Arize Phoenix) — an in-repo umbrella app
  # (`apps/fermix_opik`), compiled into every dev/prod build (so a
  # `brew`-installed binary carries it), inert until a destination's switch,
  # `FERMIX_OPIK_ENABLED` or `FERMIX_ARIZE_PHOENIX_ENABLED`, is set in the daemon
  # env: `FermixOpik.enabled?` gates startup (empty supervisor, no telemetry
  # handler attached, zero overhead when off). `only: [:dev, :prod]` keeps
  # `fermix_core`'s recursive test run from loading it, so `mix test` can never
  # ship fixture traces to a trace destination.
  #
  # It lives in core because it is BEAM code (a telemetry handler in this VM) — it
  # must be compiled in and cannot be a pull-on-enable plugin (runtime BEAM loading
  # is unsupported; MILESTONE_8 §4/§14.3: an Elixir "plugin" belongs in core).
  defp opik_dep do
    [{:fermix_opik, in_umbrella: true, only: [:dev, :prod]}]
  end
end
