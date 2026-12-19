import Config

# --- stdout purity for the verbs whose stdout is a wire (must stay first) ---
#
# An ACP agent's stdout carries JSON-RPC and nothing else — one stray byte
# desynchronizes the client's framing — and every `--json` verb prints one
# schema-versioned envelope there that a caller decodes without stripping
# anything first (M38 §4.6). `Fermix.CLI.StdoutPurity` moves the VM's default
# logger handler to stderr, but any verb's own code is far too late: this file
# is the boot config-provider chain (release boot order is kernel → stdlib →
# `Config.Provider.boot` → … → logger → … → fermix_core), so the config
# hydration below logs — an unresolvable `@keyring` sentinel warns, a plaintext
# secret warns — while the only handler alive is the one kernel installed on
# `:standard_io`. Those bytes reach stdout before the verb ever runs, and a
# headless Linux host with a locked keyring is exactly where that happens.
#
# So make the move here, before anything can log, and scope it to the verbs
# that need it: nothing else about this process changes.
raw_argv =
  if Code.ensure_loaded?(Burrito.Util) and
       function_exported?(Burrito.Util, :running_standalone?, 0) and
       Burrito.Util.running_standalone?() do
    # A Burrito binary's argv reaches the VM as plain arguments, not System.argv.
    # Read it exactly as `FermixCore.Application.start/2` reads it to dispatch.
    Burrito.Util.Args.argv()
  else
    System.argv()
  end

# The verb is the first argument, as `Fermix.CLI.main/1` reads it. A `--`
# separator is a shell artifact of `mix run … -- acp`, never a verb, so drop it
# before looking; anything else in argv is the verb's own business.
cli_argv = Enum.reject(raw_argv, &(&1 == "--"))

# Which argv has a wire on stdout is `StdoutPurity.wire_stdout?/1`, the one
# predicate `Fermix.CLI.main/1` asks too: the `logger` application starts after
# this file and installs its own handler on stdout, so main makes the move
# again before it dispatches.
if Code.ensure_loaded?(Fermix.CLI.StdoutPurity) and
     function_exported?(Fermix.CLI.StdoutPurity, :wire_stdout?, 1) and
     function_exported?(Fermix.CLI.StdoutPurity, :route_logs_to_stderr, 0) and
     Fermix.CLI.StdoutPurity.wire_stdout?(cli_argv) do
  case Fermix.CLI.StdoutPurity.route_logs_to_stderr() do
    :ok ->
      :ok

    {:error, reason} ->
      # Not fatal here: `Fermix.CLI.main/1` makes the move again before the
      # verb runs, and refuses the verb if it still cannot. Say what boot could
      # not do, on the channel that is not the wire.
      IO.puts(
        :standard_error,
        "fermix: boot logging stayed on stdout — " <>
          Fermix.CLI.StdoutPurity.message(reason)
      )
  end
end

# --- `fermix service run` home binding (must precede the config reader) -----
#
# The systemd vendor unit a Linux package installs starts `fermix service run`
# and carries no `FERMIX_HOME`: one unit file serves every account on the
# machine, and the home each account chose is the CLI-owned binding at
# `$XDG_CONFIG_HOME/fermix/service.json` (M38 §4.2, §4.7).
#
# It has to be resolved HERE, before the configuration reader below, because
# that reader is what decides which home's `config.toml`, secrets, sockets and
# memory database this daemon uses. A missing or invalid binding refuses the
# boot loudly: defaulting to `~/.fermix` would silently start a daemon on
# somebody else's data, which is the one outcome the binding exists to prevent.
service_run? =
  case cli_argv do
    ["service", "run" | _rest] -> true
    _other -> false
  end

if service_run? and Code.ensure_loaded?(FermixCore.BuildInfo) and
     function_exported?(FermixCore.BuildInfo, :distribution_identity, 0) and
     FermixCore.BuildInfo.distribution_identity() == "linux_package" and
     Code.ensure_loaded?(Fermix.CLI.Service.Binding) and
     function_exported?(Fermix.CLI.Service.Binding, :read, 1) do
  case Fermix.CLI.Service.Binding.read([]) do
    {:ok, %{home: home}} ->
      System.put_env("FERMIX_HOME", home)

    {:error, :missing} ->
      raise "fermix service run: no service binding; run fermix service install --home <path>"

    {:error, {:invalid, sentence}} ->
      raise "fermix service run: " <> sentence
  end
end

# --- a source checkout names its home (must precede the config reader) ------
#
# Every `mix` command that loads this file reads, migrates and then boots the
# home it finds, and with no FERMIX_HOME that is the installed app's
# `~/.fermix`, whose engine may be another release: a `mix run --no-start` in
# a checkout once moved a live home's sandbox settings out of the config.toml
# its engine reads. So in a source checkout (`:dev`) there is no default home;
# a release and the test suite (which names its own) are not affected.
if Code.ensure_loaded?(FermixCore.Setup.ConfigStore) and
     function_exported?(FermixCore.Setup.ConfigStore, :source_home, 2) do
  case FermixCore.Setup.ConfigStore.source_home(config_env(), System.get_env("FERMIX_HOME")) do
    :ok -> :ok
    {:error, sentence} -> raise "fermix: " <> sentence
  end
end

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/fermix_web start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :fermix_web, FermixWebWeb.Endpoint, server: true
end

# Hydrate Application env from the persisted ConfigStore snapshot. This is
# the single source of truth for "what was set during setup". Any key added
# to ConfigStore.persistable_snapshot/1 + apply_snapshot/1 lands in env
# automatically — runtime.exs only needs to apply env-var overlays below.
# This is the boot config-provider chain: it runs before any application (and
# thus before `CommandHost.Supervisor`) exists, so every keyring sentinel read
# it triggers must run `security`/`secret-tool` inline. Pass `supervised: false`
# from here — the one entry point that knows there is no supervision tree yet.
if Code.ensure_loaded?(FermixCore.Setup.ConfigStore) and
     function_exported?(FermixCore.Setup.ConfigStore, :bootstrap_runtime_config, 0) do
  case FermixCore.Setup.ConfigStore.bootstrap_runtime_config(supervised: false) do
    :ok ->
      :ok

    {:error, reason} ->
      raise "FermixCore.Setup.ConfigStore.bootstrap_runtime_config failed: " <>
              FermixCore.Setup.ConfigStore.load_error_sentence(reason)
  end

  # The provider that reads this file re-applies sys.config over the environment
  # afterwards (no reboot), so the hydration above survives only for keys
  # sys.config does not carry. Restating every hydrated key as configuration is
  # what makes the settings file win over a compile-time default on a release
  # boot; the env-var overlays below still merge over these. A key with no
  # compile-time default restates to itself.
  for {key, value} <- FermixCore.Setup.ConfigStore.hydrated_environment() do
    config :fermix_core, key, value
  end
end

# --- the HTTP listener's port (M38 §4.7) ------------------------------------
#
# Resolved AFTER the hydration above, because on a packaged engine the answer is
# `[fermix_web] port` from this home's settings file and that is what hydration
# just read. Two distribution configurations, one resolver: a packaged engine
# refuses a `PORT` override outright (one unit file serves every account and
# carries no per-account values, so a shell variable that moved the listener
# would leave a daemon answering where nothing can predict); every other
# distribution keeps `PORT`, then the persisted setting, then the default.
#
# A refusal raises here rather than starting on an unexplained port, which is
# §4.7's rule for the listener: bind failure is a named boot failure, not a
# daemon accepted with a missing browser door.
web_listener =
  FermixCore.Setup.WebListener.port(
    FermixCore.BuildInfo.distribution_identity(),
    System.get_env()
  )

web_listener_port =
  case web_listener do
    {:ok, %{port: port}} ->
      port

    {:error, {:port_not_used, sentence}} ->
      raise "fermix: " <> sentence

    {:error, {:invalid_port, :environment, value}} ->
      raise "fermix: PORT=#{inspect(value)} is not a usable port number"
  end

config :fermix_web, FermixWebWeb.Endpoint, http: [port: web_listener_port]

workspace_paths =
  if Code.ensure_loaded?(FermixCore.Setup.ConfigStore) and
       function_exported?(FermixCore.Setup.ConfigStore, :workspace_paths, 0) do
    FermixCore.Setup.ConfigStore.workspace_paths()
  else
    # Mirror ConfigStore.fermix_home/0: a blank FERMIX_HOME ("") is truthy, so
    # `|| default` would not fall back and workspace paths would go cwd-relative
    # (e.g. ./skills). Treat blank as unset.
    fermix_home =
      case System.get_env("FERMIX_HOME") do
        home when is_binary(home) and home != "" -> home
        _ -> Path.join(System.user_home!(), ".fermix")
      end

    %{
      bootstrap: Path.join(fermix_home, "bootstrap"),
      skills: Path.join(fermix_home, "skills"),
      plugins: Path.join(fermix_home, "plugins"),
      journals: Path.join(fermix_home, "journals"),
      traces: Path.join(fermix_home, "traces"),
      logs: Path.join(fermix_home, "logs")
    }
  end

# Env-var overlays: layered on top of whatever ConfigStore hydrated above.

existing_providers = Application.get_env(:fermix_core, :providers, [])
existing_openai = Keyword.get(existing_providers, :openai, [])
existing_openai_codex = Keyword.get(existing_providers, :openai_codex, [])
existing_anthropic = Keyword.get(existing_providers, :anthropic, [])
existing_xai = Keyword.get(existing_providers, :xai, [])
existing_openrouter = Keyword.get(existing_providers, :openrouter, [])
existing_ollama = Keyword.get(existing_providers, :ollama, [])
existing_mistral = Keyword.get(existing_providers, :mistral, [])
existing_venice = Keyword.get(existing_providers, :venice, [])
existing_vercel = Keyword.get(existing_providers, :vercel, [])

# The one environment rule for credentials and auth modes: a nonblank variable
# overlays the TOML-hydrated value, and an empty or absent one leaves it
# untouched. `System.get_env(name) || stored` would let an exported empty
# variable blank a stored secret, so every overlay below goes through here.
put_env_overlay = fn config, key, env_name ->
  case System.get_env(env_name) do
    nil -> config
    "" -> config
    value -> Keyword.put(config, key, value)
  end
end

# Provider, model, and reasoning effort are config-only (set via the wizard /
# web setup), never env overlays. An env var that silently re-points the active
# provider could desync it from its model, and an env-set primary would fight the
# `primary = true` flag that PrimaryConfig actually routes on. Only credentials
# (API keys, auth modes) are read from the environment below.
merged_openai =
  existing_openai
  |> Keyword.delete(:auth_mode)
  |> Keyword.put_new(:api_key, "")
  |> put_env_overlay.(:api_key, "OPENAI_API_KEY")

merged_openai_codex = existing_openai_codex

merged_anthropic =
  existing_anthropic
  |> put_env_overlay.(:api_key, "ANTHROPIC_API_KEY")
  |> put_env_overlay.(:auth_mode, "FERMIX_ANTHROPIC_AUTH_MODE")

merged_xai =
  existing_xai
  |> put_env_overlay.(:api_key, "XAI_API_KEY")
  |> put_env_overlay.(:base_url, "XAI_BASE_URL")
  |> put_env_overlay.(:auth_mode, "FERMIX_XAI_AUTH_MODE")

merged_openrouter =
  existing_openrouter
  |> put_env_overlay.(:api_key, "OPENROUTER_API_KEY")

merged_ollama =
  existing_ollama
  |> put_env_overlay.(:base_url, "OLLAMA_BASE_URL")

merged_mistral =
  existing_mistral
  |> put_env_overlay.(:api_key, "MISTRAL_API_KEY")

# Credential only: Venice's base URL stays a config value (M49 §3.1), so there
# is no VENICE_BASE_URL overlay to drift from what setup persisted.
merged_venice =
  existing_venice
  |> put_env_overlay.(:api_key, "VENICE_API_KEY")

# Credential only, as for Venice: the gateway's base URL stays a config value.
merged_vercel =
  existing_vercel
  |> put_env_overlay.(:api_key, "AI_GATEWAY_API_KEY")

merged_providers =
  existing_providers
  |> Keyword.put(:openai, merged_openai)
  |> Keyword.put(:openai_codex, merged_openai_codex)
  |> Keyword.put(:anthropic, merged_anthropic)
  |> Keyword.put(:xai, merged_xai)
  |> Keyword.put(:openrouter, merged_openrouter)
  |> Keyword.put(:ollama, merged_ollama)
  |> Keyword.put(:mistral, merged_mistral)
  |> Keyword.put(:venice, merged_venice)
  |> Keyword.put(:vercel, merged_vercel)

config :fermix_core, providers: merged_providers

existing_trace = Application.get_env(:fermix_core, :trace, [])
existing_log = Application.get_env(:fermix_core, :log, [])
existing_memory = Application.get_env(:fermix_core, :memory, [])
existing_prompt_bootstrap = Application.get_env(:fermix_core, :prompt_bootstrap, [])
existing_realtime = Application.get_env(:fermix_core, :realtime, [])

env_bool = fn name ->
  case System.get_env(name) do
    nil -> :__unset__
    "" -> :__unset__
    value when value in ["1", "true", "TRUE", "yes", "YES", "y", "Y"] -> true
    value when value in ["0", "false", "FALSE", "no", "NO", "n", "N"] -> false
    value -> raise ArgumentError, "#{name}=#{inspect(value)} must be a boolean"
  end
end

env_positive_int = fn name ->
  case System.get_env(name) do
    nil ->
      :__unset__

    "" ->
      :__unset__

    value ->
      case Integer.parse(value) do
        {integer, ""} when integer > 0 ->
          integer

        _invalid ->
          raise ArgumentError, "#{name}=#{inspect(value)} must be a positive integer"
      end
  end
end

env_string = fn name ->
  case System.get_env(name) do
    nil -> :__unset__
    "" -> :__unset__
    value -> value
  end
end

put_overlay = fn config, key, value ->
  case value do
    :__unset__ -> config
    value -> Keyword.put(config, key, value)
  end
end

memory_enabled =
  case System.get_env("FERMIX_MEMORY_ENABLED") do
    "0" -> false
    "false" -> false
    "FALSE" -> false
    "1" -> true
    "true" -> true
    "TRUE" -> true
    _ -> Keyword.get(existing_memory, :enabled, true)
  end

memory_paths = FermixCore.Setup.ConfigStore.memory_paths()

memory_database_path =
  System.get_env("FERMIX_MEMORY_DB_PATH") || memory_paths.database_path

memory_prompt_base_dir =
  System.get_env("FERMIX_MEMORY_PROMPT_DIR") || memory_paths.prompt_base_dir

config :fermix_core,
       :memory,
       Keyword.merge(existing_memory,
         enabled: memory_enabled,
         database_path: memory_database_path,
         prompt_base_dir: memory_prompt_base_dir
       )

realtime_env =
  existing_realtime
  |> put_overlay.(:enabled, env_bool.("FERMIX_REALTIME_ENABLED"))
  |> put_overlay.(:provider, env_string.("FERMIX_REALTIME_PROVIDER"))
  |> put_overlay.(:model, env_string.("FERMIX_REALTIME_MODEL"))
  |> put_overlay.(:voice, env_string.("FERMIX_REALTIME_VOICE"))
  |> put_overlay.(:max_session_minutes, env_positive_int.("FERMIX_REALTIME_MAX_SESSION_MINUTES"))
  |> put_overlay.(
    :max_estimated_cost_cents_per_session,
    case env_positive_int.("FERMIX_REALTIME_MAX_COST_CENTS") do
      :__unset__ -> env_positive_int.("FERMIX_REALTIME_MAX_ESTIMATED_COST_CENTS_PER_SESSION")
      value -> value
    end
  )
  |> put_overlay.(:persist_transcripts, env_bool.("FERMIX_REALTIME_PERSIST_TRANSCRIPTS"))
  |> FermixCore.Realtime.Config.normalize()
  |> FermixCore.Realtime.Config.to_keyword()

config :fermix_core, :realtime, realtime_env

config :fermix_core,
       :prompt_bootstrap,
       Keyword.merge(existing_prompt_bootstrap,
         bootstrap_dir:
           System.get_env("FERMIX_BOOTSTRAP_DIR") ||
             workspace_paths.bootstrap
       )

config :fermix_core,
       :trace,
       Keyword.merge(existing_trace,
         base_dir: System.get_env("FERMIX_TRACE_DIR") || workspace_paths.traces
       )

existing_telemetry = Application.get_env(:fermix_core, :telemetry, [])

# Content capture (prompt/response/tool bodies in traces). ON by default. The
# JSONL traces live under FERMIX_HOME (0700) and the trace destinations run on
# this machine by default, so full-fidelity bodies never leave the machine — and
# a trace without the request and the response cannot answer the questions
# traces exist to answer.
# `FERMIX_TRACE_CONTENT=0` suppresses it.
#
# This is the ONE place the default is decided. A value already set at
# compile time wins over the default (the test env pins the lean posture so the
# suite establishes its own precondition), and the env var wins over both.
capture_content =
  case env_bool.("FERMIX_TRACE_CONTENT") do
    :__unset__ -> Keyword.get(existing_telemetry, :capture_content, true)
    explicit -> explicit
  end

config :fermix_core,
       :telemetry,
       Keyword.put(existing_telemetry, :capture_content, capture_content)

config :fermix_core,
       :log,
       Keyword.merge(existing_log,
         file: System.get_env("FERMIX_LOG_FILE") || Path.join(workspace_paths.logs, "fermix.log")
       )

existing_telegram = Application.get_env(:fermix_channels, :telegram, [])

# The bot token is a secret OWNED by each FERMIX_HOME's config.toml (resolved
# from the keychain / plaintext / `source = "command"` at boot by ConfigStore).
# It is deliberately NOT read from the environment: a single exported
# TELEGRAM_BOT_TOKEN would shadow every instance's per-home config and collapse
# dev + prod onto one token, so both pollers race on getUpdates and Telegram
# 409s. Config is the single source of truth — no env overlay.
telegram_overrides =
  case System.get_env("TELEGRAM_ALLOWED_USER_IDS") do
    nil ->
      []

    "" ->
      [allowed_user_ids: []]

    ids ->
      [
        allowed_user_ids:
          ids |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.map(&String.to_integer/1)
      ]
  end

merged_telegram = Keyword.merge(existing_telegram, telegram_overrides)

config :fermix_channels, telegram: merged_telegram

existing_whatsapp = Application.get_env(:fermix_channels, :whatsapp, [])

whatsapp_mode =
  case System.get_env("WHATSAPP_MODE") do
    "webhook" -> :webhook
    _ -> Keyword.get(existing_whatsapp, :mode, :webhook)
  end

whatsapp_overrides =
  [
    access_token: Keyword.get(existing_whatsapp, :access_token, ""),
    phone_number_id:
      System.get_env("WHATSAPP_PHONE_NUMBER_ID") ||
        Keyword.get(existing_whatsapp, :phone_number_id, ""),
    verify_token: Keyword.get(existing_whatsapp, :verify_token, ""),
    app_secret: Keyword.get(existing_whatsapp, :app_secret, ""),
    mode: whatsapp_mode
  ]
  |> put_env_overlay.(:access_token, "WHATSAPP_ACCESS_TOKEN")
  |> put_env_overlay.(:verify_token, "WHATSAPP_VERIFY_TOKEN")
  |> put_env_overlay.(:app_secret, "WHATSAPP_APP_SECRET")

whatsapp_overrides =
  case System.get_env("WHATSAPP_ALLOWED_SENDER_IDS") do
    nil ->
      whatsapp_overrides

    "" ->
      Keyword.put(whatsapp_overrides, :allowed_sender_ids, [])

    ids ->
      Keyword.put(
        whatsapp_overrides,
        :allowed_sender_ids,
        ids |> String.split(",") |> Enum.map(&String.trim/1)
      )
  end

merged_whatsapp = Keyword.merge(existing_whatsapp, whatsapp_overrides)

config :fermix_channels, whatsapp: merged_whatsapp

existing_discord = Application.get_env(:fermix_channels, :discord, [])

discord_mode =
  case System.get_env("DISCORD_MODE") do
    "gateway" -> :gateway
    _ -> Keyword.get(existing_discord, :mode, :gateway)
  end

discord_overrides =
  [
    bot_token: Keyword.get(existing_discord, :bot_token, ""),
    bot_user_id:
      System.get_env("DISCORD_BOT_USER_ID") || Keyword.get(existing_discord, :bot_user_id, ""),
    mode: discord_mode
  ]
  |> put_env_overlay.(:bot_token, "DISCORD_BOT_TOKEN")

discord_overrides =
  case System.get_env("DISCORD_ALLOWED_USER_IDS") do
    nil ->
      discord_overrides

    "" ->
      Keyword.put(discord_overrides, :allowed_user_ids, [])

    ids ->
      Keyword.put(
        discord_overrides,
        :allowed_user_ids,
        ids |> String.split(",") |> Enum.map(&String.trim/1)
      )
  end

merged_discord = Keyword.merge(existing_discord, discord_overrides)

config :fermix_channels, discord: merged_discord

existing_slack = Application.get_env(:fermix_channels, :slack, [])

slack_mode =
  case System.get_env("SLACK_MODE") do
    "webhook" -> :webhook
    _ -> Keyword.get(existing_slack, :mode, :webhook)
  end

slack_overrides =
  [
    bot_token: Keyword.get(existing_slack, :bot_token, ""),
    signing_secret: Keyword.get(existing_slack, :signing_secret, ""),
    app_token: Keyword.get(existing_slack, :app_token, ""),
    mode: slack_mode
  ]
  |> put_env_overlay.(:bot_token, "SLACK_BOT_TOKEN")
  |> put_env_overlay.(:signing_secret, "SLACK_SIGNING_SECRET")
  |> put_env_overlay.(:app_token, "SLACK_APP_TOKEN")

slack_overrides =
  case System.get_env("SLACK_ALLOWED_USER_IDS") do
    nil ->
      slack_overrides

    "" ->
      Keyword.put(slack_overrides, :allowed_user_ids, [])

    ids ->
      Keyword.put(
        slack_overrides,
        :allowed_user_ids,
        ids |> String.split(",") |> Enum.map(&String.trim/1)
      )
  end

merged_slack = Keyword.merge(existing_slack, slack_overrides)

config :fermix_channels, slack: merged_slack

existing_signal = Application.get_env(:fermix_channels, :signal, [])

signal_mode =
  case System.get_env("SIGNAL_MODE") do
    "subprocess" -> :subprocess
    _ -> Keyword.get(existing_signal, :mode, :subprocess)
  end

signal_overrides = [
  account: System.get_env("SIGNAL_ACCOUNT") || Keyword.get(existing_signal, :account, ""),
  cli_path: System.get_env("SIGNAL_CLI_PATH") || Keyword.get(existing_signal, :cli_path, ""),
  mode: signal_mode
]

signal_overrides =
  case System.get_env("SIGNAL_ALLOWED_SENDER_IDS") do
    nil ->
      signal_overrides

    "" ->
      Keyword.put(signal_overrides, :allowed_sender_ids, [])

    ids ->
      Keyword.put(
        signal_overrides,
        :allowed_sender_ids,
        ids |> String.split(",") |> Enum.map(&String.trim/1)
      )
  end

merged_signal = Keyword.merge(existing_signal, signal_overrides)

config :fermix_channels, signal: merged_signal

# The acp surface has no env-var overlay — `enabled` is a setting, and settings
# live in config.toml. It still has to be re-declared like its five siblings
# above: in a release the config provider merges what THIS file declares over
# the compile-time config and then `Application.put_all_env/2`s the result, so a
# `:fermix_channels` key that config/config.exs declares and runtime.exs does
# not would be reset to its compile-time default — silently discarding the
# operator's persisted `enabled = false`. Re-declaring the hydrated value is
# what makes the TOML win.
config :fermix_channels, acp: Application.get_env(:fermix_channels, :acp, [])

# iMessage has no env-var overlay either: nothing in its section is a secret,
# and the channel exists only on a Mac in a user session, where setup writes the
# file. Re-declared for the same release-provider reason as acp above.
config :fermix_channels, imessage: Application.get_env(:fermix_channels, :imessage, [])

# Mobile settings are owned by config.toml. The APNs credential is the one
# exception: SecretPaths declares FERMIX_APNS_KEY as a credential source, so a
# nonblank value overlays only the nested secret after ConfigStore hydration.
existing_mobile = Application.get_env(:fermix_channels, :mobile, [])
existing_mobile_push = Keyword.get(existing_mobile, :push, [])

mobile_push = existing_mobile_push |> put_env_overlay.(:key, "FERMIX_APNS_KEY")

config :fermix_channels, mobile: Keyword.put(existing_mobile, :push, mobile_push)

if config_env() == :prod do
  # The secret key base that signs Phoenix session cookies is not set here:
  # this file runs for every verb, and a verb that serves nothing must write
  # no home (`fermix --version` once made `secret_key_base`). The boot that
  # serves the web listener resolves it (`FermixCore.BootProfile.prepare/2`).
  host = System.get_env("PHX_HOST") || "localhost"

  config :fermix_web, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  # Default to loopback so a fresh local install does not expose the
  # endpoint to the LAN. Operators serving the daemon across a network
  # opt in explicitly via FERMIX_HTTP_BIND (e.g. `0.0.0.0` for IPv4 any,
  # `::` for IPv6 any, or a specific interface IP).
  bind_str = System.get_env("FERMIX_HTTP_BIND") || "127.0.0.1"

  http_bind =
    case :inet.parse_address(String.to_charlist(bind_str)) do
      {:ok, address} ->
        address

      {:error, _} ->
        raise "FERMIX_HTTP_BIND must be a valid IP address; got: #{inspect(bind_str)}"
    end

  config :fermix_web, FermixWebWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [ip: http_bind],
    # The daemon serves its web UI on loopback; allow both loopback origins
    # (and the configured PHX_HOST) so the LiveView socket isn't rejected when
    # the browser uses 127.0.0.1 instead of localhost.
    check_origin: ["//localhost", "//127.0.0.1", "//#{host}"]

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :fermix_web, FermixWebWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://hexdocs.pm/plug/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :fermix_web, FermixWebWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.
end
