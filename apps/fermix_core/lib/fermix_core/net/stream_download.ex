defmodule FermixCore.Net.StreamDownload do
  @moduledoc """
  Streaming file download + streaming SHA-256 verification.

  Lifted out of `Fermix.CLI.Upgrade.Swapper` so the binary-upgrade path and the
  plugin-distribution fetcher share one implementation: download a URL straight
  to disk via `Req`'s `into: File.stream!` (never buffering the whole artifact
  in memory), and verify a file's SHA-256 by streaming it in 64 KB chunks. Both
  are deterministic and fail loud — a non-200 status or a hash mismatch returns
  an error tuple, never a partial success.
  """

  alias FermixCore.Net.Egress

  @chunk_bytes 64 * 1024
  # Idle cap: fail a stalled/dead connection rather than holding the plugin
  # store lock (and an open socket) indefinitely. Bounds *idle* time between
  # received bytes, so a slow-but-progressing download is not killed.
  # `req_options` can override it.
  @receive_timeout_ms 60_000

  @doc """
  Stream a URL to `path`. `req_options` are merged into (and override) the
  `Req.get/2` call (tests pass `plug:` for in-process stubbing). Only HTTP 200
  is success. `on_bytes` is told the size of each piece of a 200 response's body
  as it is written, so a caller can show progress; the file is closed on every
  path.
  """
  @spec download(String.t(), Path.t(), keyword(), (non_neg_integer() -> any())) ::
          :ok | {:error, term()}
  def download(url, path, req_options \\ [], on_bytes \\ fn _bytes -> :ok end)
      when is_binary(url) and is_binary(path) and is_list(req_options) and
             is_function(on_bytes, 1) do
    case File.open(path, [:write, :binary, :raw]) do
      {:ok, file} ->
        try do
          request(url, req_options, writer(file, on_bytes))
        after
          File.close(file)
        end

      {:error, reason} ->
        {:error, {:download_failed, reason, url}}
    end
  end

  defp request(url, req_options, into) do
    base = [raw: true, into: into, receive_timeout: @receive_timeout_ms]

    request =
      [method: :get, url: url]
      |> Keyword.merge(base ++ req_options)
      |> Req.new()
      |> Egress.attach(:direct)

    case Req.request(request) do
      {:ok, %Req.Response{status: 200}} -> :ok
      {:ok, %Req.Response{status: status}} -> {:error, {:download_status, status, url}}
      {:error, reason} -> {:error, {:download_failed, reason, url}}
    end
  end

  # Req hands this every response's body: a redirect's text, an error page, and
  # each retry's 200 from its first byte again. Only a 200 body is the file, and
  # the first piece of each one starts the file over, so neither a redirect's
  # body nor a dropped try's bytes stay in front of it.
  defp writer(file, on_bytes) do
    fn
      {:data, data}, {request, %Req.Response{status: 200} = response} ->
        response = start_body(file, response)
        :ok = :file.write(file, data)
        on_bytes.(byte_size(data))
        {:cont, {request, response}}

      {:data, _not_the_file}, acc ->
        {:cont, acc}
    end
  end

  defp start_body(file, response) do
    if Req.Response.get_private(response, :download_started) do
      response
    else
      {:ok, 0} = :file.position(file, 0)
      :ok = :file.truncate(file)
      Req.Response.put_private(response, :download_started, true)
    end
  end

  @doc """
  Stream `path` in #{div(@chunk_bytes, 1024)} KB chunks and compare its
  lowercase-hex SHA-256 against `expected_hex` (case-insensitive).
  """
  @spec check_sha256(Path.t(), String.t()) :: :ok | {:error, term()}
  def check_sha256(path, expected_hex) when is_binary(path) and is_binary(expected_hex) do
    actual =
      path |> File.stream!([], @chunk_bytes) |> hash_stream() |> Base.encode16(case: :lower)

    if actual == String.downcase(expected_hex) do
      :ok
    else
      {:error, {:sha256_mismatch, expected: expected_hex, actual: actual}}
    end
  end

  defp hash_stream(stream) do
    stream
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
  end
end
