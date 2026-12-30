defmodule FermixOpik.ArizePhoenix.Client do
  @moduledoc """
  Thin HTTP client for Arize Phoenix's REST span ingestion.

  Translates a closed trace with `FermixOpik.ArizePhoenix.Spans` and posts all
  of its spans in one request to `/v1/projects/{project}/spans`. Phoenix
  creates the project on its first span and queues accepted spans for
  insertion, answering 202. The local Phoenix needs no auth.

  Each request gets at most three attempts on transient HTTP/transport failures
  (503 is Phoenix's "ingestion queue full"), with 500ms and 1s backoff. Phoenix
  inserts nothing from a request holding any duplicate span, so a 400 naming
  every span a duplicate and none invalid means an earlier attempt already
  delivered the trace: that is success. One naming only some of them is a retry
  that landed while an earlier attempt was still being inserted, which may yet
  complete: an error, logged as delivery state unknown rather than refused.
  Every other reply is a logged refusal.
  """

  @behaviour FermixOpik.Destination

  require Logger

  alias FermixOpik.ArizePhoenix.Spans
  alias FermixOpik.Http

  @excerpt_chars 300

  @type config :: %{base_url: String.t(), project: String.t()}

  @doc """
  Send one closed trace (`%{trace: map, spans: [map]}`) to Phoenix.

  Returns `:ok` once Phoenix holds every span, `{:error, reason}` otherwise
  (`{:http, status, body_excerpt}` for a refused request). Never raises on a
  reply or transport failure.
  """
  @spec send_trace(config(), FermixOpik.Aggregation.closed(), keyword()) :: :ok | {:error, term()}
  def send_trace(%{base_url: base_url, project: project}, closed, opts \\ []) do
    spans = closed |> Http.sanitize() |> Spans.from_closed()
    url = base_url <> "/v1/projects/" <> URI.encode(project, &URI.char_unreserved?/1) <> "/spans"

    options = [
      json: %{data: spans},
      # Phoenix refuses a re-sent span as a duplicate, which `reply/2` reads as
      # delivered, so repeating the request is safe.
      retry: :transient,
      max_retries: 2,
      retry_delay: fn attempt -> 500 * (attempt + 1) end,
      receive_timeout: 10_000
    ]

    url |> Http.post(options, opts) |> reply(project)
  end

  defp reply({:ok, %{status: 202}}, _project), do: :ok

  defp reply({:ok, %{status: 400, body: body}}, project) do
    case duplicates(decode(body)) do
      :all -> :ok
      {:some, stored, received} -> unknown(body, project, stored, received)
      :none -> refused(400, body, project)
    end
  end

  defp reply({:ok, %{status: status, body: body}}, project), do: refused(status, body, project)

  defp reply({:error, reason}, project) do
    Logger.warning("Arize Phoenix request for project #{project} failed: #{inspect(reason)}")
    {:error, reason}
  end

  defp unknown(body, project, stored, received) do
    excerpt = excerpt(body)

    Logger.warning(
      "Arize Phoenix delivery state unknown for project #{project}: #{stored} of " <>
        "#{received} spans already stored, so an earlier attempt may still be inserting " <>
        "the rest; this request inserted none: HTTP 400 #{excerpt}"
    )

    {:error, {:http, 400, excerpt}}
  end

  defp refused(status, body, project) do
    excerpt = excerpt(body)

    Logger.warning(
      "Arize Phoenix refused spans for project #{project}: HTTP #{status} #{excerpt}"
    )

    {:error, {:http, status, excerpt}}
  end

  # Phoenix sends this reply as text/plain, so Req leaves the JSON undecoded.
  defp decode(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded
      {:error, %Jason.DecodeError{}} -> body
    end
  end

  defp decode(body), do: body

  defp duplicates(%{"total_invalid" => 0, "total_duplicates" => n, "total_received" => n})
       when is_integer(n) and n > 0,
       do: :all

  defp duplicates(%{"total_invalid" => 0, "total_duplicates" => stored, "total_received" => n})
       when is_integer(stored) and is_integer(n) and stored > 0 and stored < n,
       do: {:some, stored, n}

  defp duplicates(_reply), do: :none

  defp excerpt(body) when is_binary(body), do: String.slice(body, 0, @excerpt_chars)
  defp excerpt(body), do: body |> inspect() |> String.slice(0, @excerpt_chars)
end
