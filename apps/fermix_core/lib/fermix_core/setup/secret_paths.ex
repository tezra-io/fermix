defmodule FermixCore.Setup.SecretPaths do
  @moduledoc """
  Canonical registry for setup-managed secret fields.
  """

  @type secret :: %{
          :key => atom(),
          :env => String.t(),
          :path => [atom() | String.t()],
          optional(:functionality) => String.t(),
          optional(:optional?) => boolean(),
          optional(:sandbox_env) => boolean(),
          optional(:env_overlay) => boolean(),
          optional(:plugin) => String.t()
        }

  @secrets [
    %{
      key: :openai_api_key,
      env: "OPENAI_API_KEY",
      env_overlay: true,
      path: [:fermix_core, :providers, :openai, :api_key],
      sandbox_env: true
    },
    %{
      key: :anthropic_api_key,
      env: "ANTHROPIC_API_KEY",
      env_overlay: true,
      path: [:fermix_core, :providers, :anthropic, :api_key],
      sandbox_env: true
    },
    %{
      key: :xai_api_key,
      env: "XAI_API_KEY",
      env_overlay: true,
      path: [:fermix_core, :providers, :xai, :api_key],
      sandbox_env: true
    },
    %{
      key: :openrouter_api_key,
      env: "OPENROUTER_API_KEY",
      env_overlay: true,
      path: [:fermix_core, :providers, :openrouter, :api_key],
      sandbox_env: true
    },
    %{
      key: :mistral_api_key,
      env: "MISTRAL_API_KEY",
      env_overlay: true,
      path: [:fermix_core, :providers, :mistral, :api_key],
      sandbox_env: true
    },
    %{
      key: :venice_api_key,
      env: "VENICE_API_KEY",
      env_overlay: true,
      path: [:fermix_core, :providers, :venice, :api_key],
      sandbox_env: true
    },
    # Vercel's own name for an AI Gateway key (M105 §9 D2).
    %{
      key: :vercel_api_key,
      env: "AI_GATEWAY_API_KEY",
      env_overlay: true,
      path: [:fermix_core, :providers, :vercel, :api_key],
      sandbox_env: true
    },
    %{
      key: :tavily_api_key,
      env: "TAVILY_API_KEY",
      path: [:fermix_core, :tools, :web_search, :tavily_api_key],
      functionality: "Tavily web_search backend",
      optional?: true,
      sandbox_env: true
    },
    %{
      key: :exa_api_key,
      env: "EXA_API_KEY",
      path: [:fermix_core, :tools, :web_search, :exa_api_key],
      functionality: "Exa web_search backend",
      optional?: true,
      sandbox_env: true
    },
    %{
      key: :parallel_api_key,
      env: "PARALLEL_API_KEY",
      path: [:fermix_core, :tools, :web_search, :parallel_api_key],
      functionality: "Parallel web_search backend",
      optional?: true,
      sandbox_env: true
    },
    %{
      key: :brave_api_key,
      env: "BRAVE_API_KEY",
      path: [:fermix_core, :tools, :web_search, :brave_api_key],
      # One key, two consumers (M31 §14.1): the Brave web_search backend and the
      # place_search tool. Brave need not be the active web backend.
      functionality: "Brave web_search backend and place_search",
      optional?: true,
      sandbox_env: true
    },
    %{
      key: :perplexity_api_key,
      env: "PERPLEXITY_API_KEY",
      path: [:fermix_core, :tools, :web_search, :perplexity_api_key],
      functionality: "Perplexity web_search backend",
      optional?: true,
      sandbox_env: true
    },
    %{
      key: :firecrawl_api_key,
      env: "FIRECRAWL_API_KEY",
      path: [:fermix_core, :tools, :web_search, :firecrawl_api_key],
      functionality: "Firecrawl web_search backend",
      optional?: true,
      sandbox_env: true
    },
    %{
      key: :google_api_key,
      env: "GEMINI_API_KEY",
      path: [:fermix_core, :tools, :generate_image, :google_api_key],
      functionality: "Google (Gemini) generate_image backend",
      optional?: true,
      # BEAM-internal HTTP (no subprocess), so it is not exposed via [sandbox.env].
      sandbox_env: false
    },
    %{
      key: :transcription_openai_api_key,
      env: "TRANSCRIPTION_OPENAI_API_KEY",
      path: [:fermix_core, :transcription, :openai_api_key],
      functionality: "OpenAI transcription backend (override for the chat key)",
      optional?: true,
      # BEAM-internal HTTP (no subprocess), so it is not exposed via [sandbox.env].
      sandbox_env: false
    },
    %{
      key: :transcription_xai_api_key,
      env: "TRANSCRIPTION_XAI_API_KEY",
      path: [:fermix_core, :transcription, :xai_api_key],
      functionality: "SpaceXAI transcription backend (override for the chat key)",
      optional?: true,
      # BEAM-internal HTTP (no subprocess), so it is not exposed via [sandbox.env].
      sandbox_env: false
    },
    %{
      key: :deepgram_api_key,
      env: "DEEPGRAM_API_KEY",
      path: [:fermix_core, :transcription, :deepgram_api_key],
      functionality: "Deepgram transcription backend",
      optional?: true,
      # BEAM-internal HTTP (no subprocess), so it is not exposed via [sandbox.env].
      sandbox_env: false
    },
    %{
      key: :meetings_zoom_client_secret,
      env: "MEETINGS_ZOOM_CLIENT_SECRET",
      path: [:fermix_core, :meetings, :zoom_client_secret],
      functionality: "Zoom RTMS meeting notetaker",
      optional?: true,
      # BEAM-internal HTTP/WebSocket (no subprocess), so it is not exposed via
      # [sandbox.env] — the meetbot sidecar never sees the Zoom credentials.
      sandbox_env: false
    },
    # The password of the owner's Telnyx trunk connection (M94 §12), which a
    # call hands, at its I/O boundary, to whatever dials through that one
    # connection: OpenAI on a GPT-Live call, the phone helper's dial line on its
    # stdin on a Grok call (the helper runs with an empty environment). Never a
    # command's environment, so not in [sandbox.env].
    %{
      key: :phone_calls_sip_password,
      env: "PHONE_CALLS_SIP_PASSWORD",
      path: [:fermix_core, :phone_calls, :sip_password],
      functionality: "Phone calls through the owner's Telnyx connection",
      optional?: true,
      sandbox_env: false
    },
    # The S3 target of the home's snapshots (M75 §8). BEAM-internal HTTP (no
    # subprocess), so not in [sandbox.env].
    %{
      key: :snapshot_s3_access_key_id,
      env: "SNAPSHOT_S3_ACCESS_KEY_ID",
      path: [:fermix_core, :snapshots, :s3_access_key_id],
      functionality: "Snapshots to S3 with access keys",
      optional?: true,
      sandbox_env: false
    },
    %{
      key: :snapshot_s3_secret_access_key,
      env: "SNAPSHOT_S3_SECRET_ACCESS_KEY",
      path: [:fermix_core, :snapshots, :s3_secret_access_key],
      functionality: "Snapshots to S3 with access keys",
      optional?: true,
      sandbox_env: false
    },
    %{
      key: :google_oauth_client_secret,
      env: "GOOGLE_OAUTH_CLIENT_SECRET",
      path: [:fermix_core, :oauth, "google", :client_secret]
    },
    %{
      key: :github_oauth_client_secret,
      env: "GITHUB_OAUTH_CLIENT_SECRET",
      path: [:fermix_core, :oauth, "github", :client_secret]
    },
    %{
      key: :notion_oauth_client_secret,
      env: "NOTION_OAUTH_CLIENT_SECRET",
      path: [:fermix_core, :oauth, "notion", :client_secret]
    },
    %{
      key: :x_oauth_client_secret,
      env: "X_OAUTH_CLIENT_SECRET",
      path: [:fermix_core, :oauth, "x", :client_secret]
    },
    %{
      key: :slack_oauth_client_secret,
      env: "SLACK_OAUTH_CLIENT_SECRET",
      path: [:fermix_core, :oauth, "slack", :client_secret]
    },
    %{
      key: :tesla_oauth_client_secret,
      env: "TESLA_OAUTH_CLIENT_SECRET",
      path: [:fermix_core, :oauth, "tesla", :client_secret]
    },
    %{
      key: :telegram_bot_token,
      env: "TELEGRAM_BOT_TOKEN",
      path: [:fermix_channels, :telegram, :bot_token]
    },
    %{
      key: :whatsapp_access_token,
      env: "WHATSAPP_ACCESS_TOKEN",
      env_overlay: true,
      path: [:fermix_channels, :whatsapp, :access_token]
    },
    %{
      key: :whatsapp_verify_token,
      env: "WHATSAPP_VERIFY_TOKEN",
      env_overlay: true,
      path: [:fermix_channels, :whatsapp, :verify_token]
    },
    %{
      key: :whatsapp_app_secret,
      env: "WHATSAPP_APP_SECRET",
      env_overlay: true,
      path: [:fermix_channels, :whatsapp, :app_secret]
    },
    %{
      key: :discord_bot_token,
      env: "DISCORD_BOT_TOKEN",
      env_overlay: true,
      path: [:fermix_channels, :discord, :bot_token]
    },
    %{
      key: :slack_bot_token,
      env: "SLACK_BOT_TOKEN",
      env_overlay: true,
      path: [:fermix_channels, :slack, :bot_token]
    },
    %{
      key: :slack_signing_secret,
      env: "SLACK_SIGNING_SECRET",
      env_overlay: true,
      path: [:fermix_channels, :slack, :signing_secret]
    },
    # The app-level token (`xapp-…`) Slack's Socket Mode connects with (M75).
    %{
      key: :slack_app_token,
      env: "SLACK_APP_TOKEN",
      env_overlay: true,
      path: [:fermix_channels, :slack, :app_token]
    },
    %{
      key: :mobile_apns_key,
      env: "FERMIX_APNS_KEY",
      env_overlay: true,
      path: [:fermix_channels, :mobile, :push, :key],
      functionality: "Mobile APNs push",
      optional?: true,
      sandbox_env: false
    },
    # api_key-plugin secrets (M16): the static credential an `auth: api_key`
    # plugin authenticates with (e.g. a Discord bot token). Plugin-namespaced
    # env + a per-plugin config path so they never collide with the channel
    # tokens above (e.g. the channel `DISCORD_BOT_TOKEN`). `optional?` so a
    # locked/missing keychain warns and surfaces `:needs_secret` rather than
    # crashing boot for one plugin. The `plugin` tag maps a plugin name to its
    # secret entry (`fetch_plugin/1`).
    %{
      key: :discord_plugin_secret,
      env: "FERMIX_PLUGIN_DISCORD",
      path: [:fermix_core, :plugin_secrets, "discord"],
      plugin: "discord",
      functionality: "Discord plugin",
      optional?: true
    },
    %{
      key: :agentmail_plugin_secret,
      env: "FERMIX_PLUGIN_AGENTMAIL",
      path: [:fermix_core, :plugin_secrets, "agentmail"],
      plugin: "agentmail",
      functionality: "AgentMail plugin",
      optional?: true
    },
    %{
      key: :slack_plugin_secret,
      env: "FERMIX_PLUGIN_SLACK",
      path: [:fermix_core, :plugin_secrets, "slack"],
      plugin: "slack",
      functionality: "Slack plugin",
      optional?: true
    }
  ]

  @spec all() :: [secret()]
  def all, do: @secrets

  @doc """
  The environment variable the daemon uses instead of the stored value of
  `key`, or `nil` when the stored value is the one in use.

  `config/runtime.exs` layers a variable over the stored value at every start
  for each entry marked `env_overlay`, and a blank variable counts as unset.
  For every other entry `env` is only the label the value is stored under, so
  an exported variable of that name overrides nothing. `get_env` is the
  environment the answer is about, `System.get_env/1` for this process.
  """
  @spec env_override(atom(), (String.t() -> String.t() | nil)) :: String.t() | nil
  def env_override(key, get_env \\ &System.get_env/1)
      when is_atom(key) and is_function(get_env, 1) do
    secret = fetch!(key)

    if Map.get(secret, :env_overlay, false) and get_env.(secret.env) not in [nil, ""],
      do: secret.env
  end

  @spec fetch!(atom()) :: secret()
  def fetch!(key) when is_atom(key) do
    Enum.find(@secrets, &(&1.key == key)) ||
      raise ArgumentError, "unknown setup secret key #{inspect(key)}"
  end

  @doc "The secret entry for an `api_key` plugin by name, or `nil` if it has none."
  @spec fetch_plugin(String.t()) :: secret() | nil
  def fetch_plugin(name) when is_binary(name) do
    Enum.find(@secrets, &(Map.get(&1, :plugin) == name))
  end

  @spec by_answer_key() :: keyword([atom()])
  def by_answer_key do
    Enum.map(@secrets, &{&1.key, &1.path})
  end

  @doc """
  Returns secrets whose env name should be exposed to child processes via
  `[sandbox.env.<NAME>]`. AI provider keys only; channel tokens stay
  Fermix-internal because they are consumed by BEAM-side channel modules,
  not spawned subprocesses.
  """
  @spec sandbox_env_eligible() :: [secret()]
  def sandbox_env_eligible do
    Enum.filter(@secrets, &Map.get(&1, :sandbox_env, false))
  end
end
