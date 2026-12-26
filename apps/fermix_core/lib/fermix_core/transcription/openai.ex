defmodule FermixCore.Transcription.OpenAI do
  @moduledoc """
  OpenAI transcription backend (`gpt-4o-mini-transcribe` by default).

  Multipart `POST /v1/audio/transcriptions`, model from the caller's `model:`
  opt when it carries one (a caller that selected this backend explicitly — a
  per-meeting override — brings its own id, because the shared
  `[fermix_core.transcription] model` key is snapped to the GLOBAL backend's
  family and a cross-family id 400s), else that shared key.

  The key resolves in a deterministic order
  (two valid setups of one credential source, not a Rule #12 fallback): the
  transcription-specific `[fermix_core.transcription] openai_api_key` override if
  set, else the OpenAI chat-provider key. Both are `api_key` auth only; a
  non-`api_key` auth mode is refused loudly (`{:unsupported_auth_mode, _}`), never
  silently degraded. The HTTP round-trip is wrapped in `[:fermix, :provider,
  :call]` telemetry via `Transcription.Support`.

  `open_live/2` is the one thing here that streams: a
  `FermixCore.Transcription.OpenAILive` session on the live model, whatever
  model files use. `streaming?` stays `false`, so a meeting is transcribed file
  by file with the model it always had. The session can also be opened ahead of
  the words (`waits?`).
  """

  @behaviour FermixCore.Transcription.Backend

  require Logger

  alias FermixCore.Net.HttpClient
  alias FermixCore.Net.TimeoutPolicy
  alias FermixCore.Transcription.OpenAILive
  alias FermixCore.Transcription.Support

  @base_url "https://api.openai.com/v1"
  @default_model "gpt-4o-mini-transcribe"
  @provider :openai

  @impl true
  @spec name() :: atom()
  def name, do: @provider

  @impl true
  @spec capabilities() :: FermixCore.Transcription.Backend.capabilities()
  def capabilities, do: %{streaming?: false, local?: false, live?: true, waits?: true}

  @impl true
  @spec configured?(keyword()) :: :ok | {:error, term()}
  def configured?(opts) when is_list(opts) do
    case resolve_token(opts) do
      {:ok, _token} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  @spec transcribe(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def transcribe(path, opts \\ []) when is_binary(path) do
    model = model(opts)

    case resolve_token(opts) do
      {:ok, token} ->
        Support.with_provider_call(@provider, model, opts, fn ->
          post_transcription(path, model, token, opts)
        end)

      {:error, reason} ->
        Support.provider_call_error(@provider, model, opts, reason)
    end
  end

  @impl true
  @spec open_live(pid(), keyword()) :: {:ok, pid()} | {:error, term()}
  def open_live(consumer, opts) when is_pid(consumer) and is_list(opts) do
    case resolve_token(opts) do
      {:ok, token} -> OpenAILive.open(consumer, base_url(), token, opts)
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  @spec live_settings(keyword()) :: {:ok, binary()} | {:error, term()}
  def live_settings(opts) when is_list(opts) do
    with {:ok, token} <- resolve_token(opts),
         do: {:ok, :crypto.hash(:sha256, [OpenAILive.url(base_url()), 0, token])}
  end

  defp post_transcription(path, model, token, opts) do
    case Support.multipart_fields(path, model, opts) do
      {:ok, fields} ->
        Req.new(
          url: "#{base_url()}/audio/transcriptions",
          method: :post,
          form_multipart: fields,
          receive_timeout: TimeoutPolicy.receive_timeout_for(:transcription)
        )
        |> Req.Request.put_header("authorization", "Bearer #{token}")
        |> Req.merge(Keyword.get(opts, :req_options, []))
        |> HttpClient.request("OpenAI transcription")
        |> handle_response()

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp handle_response({:ok, %Req.Response{status: 200, body: %{"text" => text}}})
       when is_binary(text) do
    {:ok, text}
  end

  defp handle_response({:ok, %Req.Response{status: status, body: body}}) do
    Logger.error("OpenAI transcription failed: #{status} - #{inspect(body)}")
    {:error, Support.http_error_message(status, body)}
  end

  defp handle_response({:error, reason}) do
    Logger.error("OpenAI transcription request failed: #{inspect(reason)}")
    {:error, Support.network_error_message(reason)}
  end

  defp resolve_token(opts) do
    case auth_mode(opts) do
      :api_key -> api_key_token(opts)
      other -> {:error, {:unsupported_auth_mode, other}}
    end
  end

  # Key resolution routes through `Support` so the blank and unresolved-`@keyring`
  # sentinels are rejected as `:absent` (never sent as a bearer token) — identical
  # to xAI/Deepgram (§5.1). The `opts[:api_key]` seam wins first, then the
  # transcription-specific `openai_api_key` override, then the reused OpenAI
  # chat-provider key; a missing key fails loud as `:not_configured`.
  defp api_key_token(opts) do
    with :absent <- Support.opts_key(opts),
         :absent <- Support.block_config_key(:openai_api_key),
         :absent <- Support.provider_key(@provider) do
      {:error, :not_configured}
    end
  end

  defp auth_mode(opts) do
    Keyword.get_lazy(opts, :auth_mode, fn ->
      case FermixCore.Config.provider(:openai) do
        {:ok, config} -> Keyword.get(config, :auth_mode, :api_key)
        _ -> :api_key
      end
    end)
  end

  defp base_url do
    case FermixCore.Config.provider(:openai) do
      {:ok, config} -> Keyword.get(config, :base_url, @base_url)
      _ -> @base_url
    end
  end

  # The caller's `model:` wins over the shared `[fermix_core.transcription]`
  # key: that key is snapped to whichever backend is the GLOBAL choice, so a
  # caller that selected this backend for one job must carry the matching id.
  # A non-binary `model:` matches no clause and raises rather than reaching the
  # API as a bogus id.
  defp model(opts) do
    case Keyword.get(opts, :model) do
      nil -> configured_model()
      model when is_binary(model) -> model
    end
  end

  defp configured_model do
    :fermix_core
    |> Application.get_env(:transcription, [])
    |> Keyword.get(:model, @default_model)
  end
end
