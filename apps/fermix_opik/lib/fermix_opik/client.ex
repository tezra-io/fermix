defmodule FermixOpik.Client do
  @moduledoc """
  Thin HTTP client for Opik's native REST batch ingestion.

  Posts whole traces (trace row + its spans) to the batch endpoints. A finished
  trace is upserted by id, so re-sending is idempotent. For a default local
  docker-compose Opik no auth is needed; Opik Cloud needs `api_key` +
  `workspace`, sent as headers.

  Each batch gets at most three attempts on transient HTTP/transport failures,
  with 500ms and 1s backoff. Exhaustion returns an error and is logged.
  """

  @behaviour FermixOpik.Destination

  require Logger

  alias FermixOpik.Http

  @type config :: %{
          base_url: String.t(),
          api_key: String.t() | nil,
          workspace: String.t() | nil
        }

  @doc """
  Send one closed trace (`%{trace: map, spans: [map]}`) to Opik.

  Returns `:ok` on success, `{:error, reason}` otherwise. Never raises.
  """
  @spec send_trace(config(), %{trace: map(), spans: [map()]}, keyword()) :: :ok | {:error, term()}
  def send_trace(config, %{trace: trace, spans: spans}, opts \\ []) do
    with :ok <- post(config, "/v1/private/traces/batch", %{traces: [trace]}, opts) do
      post_spans(config, spans, opts)
    end
  end

  defp post_spans(_config, [], _opts), do: :ok

  defp post_spans(config, spans, opts),
    do: post(config, "/v1/private/spans/batch", %{spans: spans}, opts)

  defp post(config, path, body, opts) do
    url = config.base_url <> path

    options = [
      json: Http.sanitize(body),
      headers: headers(config),
      # These batch POSTs upsert the same ids and payload on every attempt.
      retry: :transient,
      max_retries: 2,
      retry_delay: fn attempt -> 500 * (attempt + 1) end,
      receive_timeout: 10_000
    ]

    case Http.post(url, options, opts) do
      {:ok, %{status: status}} when status in 200..299 ->
        :ok

      {:ok, %{status: status, body: resp_body}} ->
        Logger.warning("Opik rejected #{path}: HTTP #{status} #{inspect(resp_body)}")
        {:error, {:http, status}}

      {:error, reason} ->
        Logger.warning("Opik request to #{path} failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp headers(config) do
    []
    |> maybe_header("authorization", config[:api_key])
    |> maybe_header("comet-workspace", config[:workspace])
  end

  defp maybe_header(headers, _name, nil), do: headers
  defp maybe_header(headers, _name, ""), do: headers
  defp maybe_header(headers, name, value), do: [{name, value} | headers]
end
