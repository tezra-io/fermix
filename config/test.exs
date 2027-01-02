import Config

# Build identity belongs to the artifact being compiled, not the operator shell.
# A test build is always a standalone test artifact, even when the caller has
# app-engine release inputs exported in their environment. Clear those inputs
# before any application module is compiled so cached BEAM files are irrelevant.
Enum.each(
  ~w(
    FERMIX_BUILD_ID
    FERMIX_BUILD_SOURCE_COMMIT
    FERMIX_BUILD_DISTRIBUTION
    FERMIX_BUILD_TARGET
  ),
  &System.delete_env/1
)

# A temp folder of this run's own, for every test and everything a test starts.
# Tests name their files there with `System.unique_integer/1`, which begins again
# with every VM, so in a shared folder a run that was killed leaves databases a
# later run opens as its own. Once per VM: a re-read of this file mid-run must not
# move the folder. The name does not begin with "fermix", which `SafeRm` takes as
# a test's own mark.
if :persistent_term.get(:fermix_test_tmp_dir, nil) == nil do
  shared = System.tmp_dir!()

  # Every path of every test holds this name, and a socket's path has 103 bytes
  # on macOS, so it is as short as can be: `mkdir`, which takes a name once,
  # keeps two runs apart, not the name.
  tmp_dir =
    Enum.find_value(1..200, fn _try ->
      name =
        46_656 |> :rand.uniform() |> Kernel.-(1) |> Integer.to_string(36) |> String.downcase()

      own = Path.join(shared, "fx" <> name)

      case File.mkdir(own) do
        :ok -> own
        {:error, :eexist} -> nil
        {:error, reason} -> raise "cannot make the run's temp folder #{own}: #{reason}"
      end
    end) || raise "no free name for the run's temp folder in #{shared}"

  :persistent_term.put(:fermix_test_tmp_dir, tmp_dir)
  System.put_env("TMPDIR", tmp_dir)
  # Only an empty folder goes, as a compile leaves it; `rmdir` refuses any other.
  System.at_exit(fn _status -> File.rmdir(tmp_dir) end)
end

# Hermetic boot. The umbrella starts before a single test runs: the config
# provider hydrates `config.toml`, `SkillRegistry` loads the installed plugin
# store, `ensure_workspace/0` creates directories. With `FERMIX_HOME` unset all
# of that reads the OPERATOR's `~/.fermix`, which the suite neither controls nor
# restores — and two of the stubs pinned below are reached at boot, before any
# test has set them up: an installed `remote_mcp` plugin sends boot into the
# provenance gate (DistVerifierStub), a `@keyring` sentinel sends it into the
# secret writer (SecretWriterStub). Either one kills `mix test` outright, and on
# a machine where boot survives the suite is reading a live home instead.
#
# So the suite supplies a home of its own when the caller left it out. An
# explicit `FERMIX_HOME` still wins — `FERMIX_HOME=$(mktemp -d) mix test` is the
# documented invocation — which also keeps a re-read of this chain
# (`Config.Reader.read!(env: :test)`) a no-op rather than moving the suite's
# home mid-run. Blank is unset, the same rule `ConfigStore.fermix_home/0` uses.
case System.get_env("FERMIX_HOME") do
  home when is_binary(home) and home != "" ->
    :ok

  _unset_or_blank ->
    System.put_env(
      "FERMIX_HOME",
      Path.join(System.tmp_dir!(), "fermix-test-home-#{System.system_time(:nanosecond)}")
    )
end

# SetupLive model-listing seam: never reach Ollama/OpenRouter from tests
# (hermetic rule); live-UI tests swap in their own stub per test.
config :fermix_web, :model_listing_impl, FermixWebWeb.TestSupport.StaticModelListing

# Hermetic default: the setup page's Claude Code import must never read the
# person's real login (the login Keychain item, `~/.claude/.credentials.json`).
# This one raises on every call, so a web test that reaches it without choosing
# a stub fails by name.
config :fermix_web, :anthropic_login_impl, FermixWebWeb.TestSupport.UnreachableAnthropicLogin

config :fermix_web, FermixWebWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "IDEc2P19ECF1+hwm0K0GriUalzvJ87GqV3JBCplMvtFgX1lnZw5n3iimO0n2KpXd",
  server: false

config :logger, level: :warning

config :fermix_core, :log, enabled: false

# M67 D3: the attachment pipeline reads a GIF's or a video's frames with the
# machine's own ffmpeg when it finds one. No test may depend on whether this
# machine has it, so the suite has none; a test that wants frames passes
# `ffmpeg:` a stub executable it made (`FermixCore.Attachments.Frames`).
config :fermix_core, :ffmpeg, :missing

# How long a test waits for a store that does not answer
# (`FermixCore.Timeouts.repo_call/0`, five seconds as it ships). A CI runner can
# stand still for longer than five, and a test about that limit gives its own.
config :fermix_core, :repo_call_ms, 30_000

# How long a test waits for the coding worker, a program of its own, to start
# (`FermixCore.Coding.Executor.WorkerManager`, fifteen seconds as it ships). A CI
# runner has taken longer.
config :fermix_core, :coding_worker_boot_ms, 45_000

# Three coding harnesses no computer has, known to the test build alone, so that every
# check and label is tried with one that nothing in the tree names
# (`FermixCore.Coding.Harnesses`). They are offered only to a test that asks for them.
config :fermix_core, :test_harnesses, [
  FermixTestSupport.PaperHarness,
  FermixTestSupport.PencilHarness,
  FermixTestSupport.ChalkHarness
]

config :fermix_core, :memory,
  enabled: false,
  extraction_enabled: false,
  extraction_context_messages: 8,
  extraction_min_confidence: 0.75,
  review_interval_hours: 24,
  review_max_messages: 40,
  review_input_token_budget: 4_000,
  review_failure_backoff_ms: 300_000,
  database_path: Path.join(System.tmp_dir!(), "fermix-test-memory.db"),
  prompt_base_dir: Path.join(System.tmp_dir!(), "fermix-test-prompt-memory"),
  prompt_user_token_cap: 800,
  prompt_memory_token_cap: 1600,
  compaction_enabled: true,
  compaction_token_budget: 8_000,
  checkpoint_persistence_enabled: true,
  scheduler_enabled: false,
  loop_detection_window: 10,
  loop_detection_warn_threshold: 3,
  loop_detection_kill_threshold: 5,
  owner_id: "default",
  agent_id: "main"

config :fermix_core, :jobs,
  scheduler_enabled: false,
  reconciliation_interval_ms: 60_000,
  default_timeout_ms: 1_800_000,
  delivery_timeout_ms: 60_000,
  delivery_channels: %{}

# Temporal reminder scheduler: a scheduler a test starts is dark unless it says
# otherwise (the jobs `scheduler_enabled` precedent), so no test runs the boot
# sweep, a due claim, or reconciliation by accident. Scheduler tests start their
# own instances with injected repo/supervisor/clock seams.
config :fermix_core, :temporal, scheduler_enabled: false

# Skill curation is off in tests: `/skills` and Doctor read the switch, and the
# daemon's child list a test reads leaves the curation clock out. Curation
# tests start their own Scheduler instances with injected seams.
config :fermix_core, :skill_curation, enabled: false

# Open loops stay off in tests; config.exs never pins the key (its default is off).
config :fermix_core, :open_loops, enabled: false

# Completion continuation is OFF in tests (config.exs wires the channels-side
# dispatcher for dev/prod): `mix test` must never re-ingest a synthesized message
# into the live gateway/agent queue. A terminal run then takes the plain durable
# delivery path. Continuation tests inject their own dispatcher stub through the
# Manager's `:continuation_dispatcher` seam.
config :fermix_core, :harness_continuation_dispatcher, nil

# Nobody gives out tokens for what a coding run asks in tests: the tokens are the
# application's, and core's own tests have no channels. A test names its own through
# the Manager's `:request_confirmations` seam, or sets this key.
config :fermix_core, :harness_request_confirmations, nil

# A phone call's backend turns are OFF in tests for the same reason: `mix test`
# must never put a call's turn on the live gateway queue. Tests inject their
# own delegate, or start the bridge against a queue of their own.
config :fermix_core, :phone_calls_delegate, nil

# Hermetic default: the browser's address checks resolve names, and a suite
# that reached a real nameserver would be host-dependent and stall on a DNS-less
# runner. Every lookup answers nothing — a failed lookup, which the policy
# allows. A test that needs answers passes the ProfileServer its own `:resolver`.
config :fermix_core, :browser_resolver, fn _host -> {:error, :nxdomain} end

# Hermetic default: `mix test` must never spawn a vendor `--version` probe or read
# the operator's `~/.codex`/`~/.claude`. The setup harness card (`:fermix_web`) and
# the doctor harness check (`:fermix_core`) both resolve their detector from config,
# so override both with an inert "no CLI installed" stub (the shape `Harness.Vendors`
# returns on a bare host). Tests exercising real detection inject their own seam.
harness_absent_detector = fn ->
  Map.new(["codex", "claude"], fn vendor ->
    {vendor, %{vendor: vendor, binary: nil, available?: false, version: nil, auth: :absent}}
  end)
end

config :fermix_core, :harness_vendor_detector, harness_absent_detector
config :fermix_web, :harness_detector, harness_absent_detector

# Hermetic default: the setup page's Apply & restart asks whether something
# brings Fermix back once it stops (`Lifecycle.restarts_itself?/0`), which reads
# this host (the build's identity, a Burrito launcher, this process's cgroup); a
# runner whose answer was yes would have the page stop the suite's VM. The suite
# is an engine run from a terminal; a case about the other answer says so itself.
config :fermix_web, :restarts_itself, fn -> false end

config :fermix_core, :prompt_bootstrap,
  bootstrap_dir: Path.join(System.tmp_dir!(), "fermix-test-bootstrap"),
  accounting_enabled: true

config :fermix_core,
  providers: [
    openai: [
      default_model: "gpt-5.4-mini",
      api_key: "test-key"
    ]
  ]

config :fermix_channels,
  telegram: [
    enabled: false,
    bot_token: "test-token"
  ],
  # Never bind a mobile listener, advertise mDNS or reach a relay from the
  # suite. Tests that exercise mobile start isolated instances on ephemeral
  # ports, and the ones that exercise remote reach turn it on themselves.
  mobile: [
    enabled: false,
    iroh: false,
    mode: :listener,
    port: 4_031,
    bind: "127.0.0.1",
    advertise_mdns: false,
    streaming: "draft",
    max_media_bytes: 20_971_520,
    media_store_max_bytes: 2_147_483_648,
    push: [enabled: false]
  ],
  # Hermetic default, same reason telegram is off above: the acp surface ships
  # enabled, and a ready test tree would bind a real `<FERMIX_HOME>/acp.sock` —
  # colliding with the operator's own daemon whenever FERMIX_HOME is unset.
  # Tests that exercise the surface put their own value in app env.
  acp: [
    enabled: false
  ]

config :phoenix, :plug_init_mode, :runtime

config :phoenix_live_view,
  enable_expensive_runtime_checks: true

config :phoenix,
  sort_verified_routes_query_params: true

# Hermetic default: tests must never touch a real OS keychain. Secure-on-save
# (SecretStore) routes through this stub; tests exercising the writer-less path
# override with FermixTestSupport.UnavailableSecretWriter. The module lives in
# the umbrella's test/support, which `fermix_core`'s `elixirc_paths(:test)`
# compiles into its ebin — every app depends on `fermix_core`, so the default
# resolves in all three suites and, unlike the old test_helper `require_file`,
# it also resolves during boot.
config :fermix_core, :secret_writer, FermixTestSupport.SecretWriterStub

# Hermetic default: the prompt seeder needs the resource registry and the memory
# repo, which a test that saves a setting has no reason to run, and a real seed
# would write prompt files into the suite's home. Seeding tests put
# `FermixCore.Prompt.SetupSeeder` back for their own scope.
config :fermix_core, :prompt_seeder, FermixTestSupport.PromptSeederStub

# Hermetic default: the machine facts the first boot seeds (the system time
# zone, the account's full name) must not come from the host running the suite.
config :fermix_core, :machine_facts, FermixTestSupport.MachineFactsStub

# Hermetic default: the host facts boot reads for the prompt's `## This Fermix`
# section (the OS version, whether the Linux desktop app is installed) must not
# come from the host running the suite.
config :fermix_core, :host_facts_reader, FermixTestSupport.HostFactsStub

# The remote_mcp provenance gate under test. DENY-BY-DEFAULT: a test that wants a
# remote plugin to load must allow-list it explicitly (DistVerifierStub.allow/2),
# so a gate that stopped verifying fails here instead of passing quietly. Never
# replace this with a permissive stub.
config :fermix_core, :plugin_provenance_verifier, FermixTestSupport.DistVerifierStub

# Hermetic default: tests must never resolve host runtimes or spawn real
# `--version` processes. The mcp host-runtime probe (RuntimeProbe) denies by
# default; tests stub success per-call via :find_executable / :version_fetch.
config :fermix_core, :runtime_probe_host, FermixTestSupport.HostRuntimeStub

# Hermetic default: the suite never runs the owner's login shell. The PATH an
# operator stdio MCP server runs with (`Capabilities.MCP.LoginPath`) is the
# suite's own; a test of the reading injects its own.
config :fermix_core, :mcp_login_shell, FermixTestSupport.LoginShellStub

# A real daemon captures prompt/response/tool bodies in traces (resolved in
# config/runtime.exs, which honours this value). The suite pins the LEAN posture
# instead of inheriting the product default, so a test asserting on captured
# content opts in explicitly in its own setup and a test asserting content is
# absent is not reading whatever an earlier module left in the app env.
config :fermix_core, :telemetry, capture_content: false
