defmodule FermixCore.Coding.Executor.ReviewSnapshot do
  @moduledoc "Capture only selected text, with the commit and index state the owner approved."
  alias FermixCore.Coding.Executor.Checkout
  alias FermixCore.Coding.Executor.Files
  alias FermixCore.Coding.Executor.Spec

  @budget 196_608
  @context 8192
  @secret ~r/(?:-----BEGIN [A-Z ]*PRIVATE KEY-----|\b(?:sk-[a-zA-Z0-9_-]{20,}|gh[pousr]_[a-zA-Z0-9]{20,})|(?:api[_-]?key|password|access_token|authorization)\s*[:=]\s*["']?(?:bearer\s+)?[a-z0-9_\/+=.-]{8,})/i

  @spec capture(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def capture(s, t, %{"files" => ids} = req) when is_list(ids) and length(ids) in 1..8 do
    with {:ok, base} <- Checkout.head(t.root),
         {:ok, read} <- gather(s, t, ids, base),
         {:ok, context} <- context(s, t, req),
         :ok <- safe(req["text"]) do
      files = Enum.reverse(read.rows)
      manifest = Enum.map(files, &metadata/1)
      evidence = Jason.encode!(%{base: base, files: files, context: context})

      case byte_size(evidence) <= @budget do
        true ->
          {:ok,
           %{
             base: base,
             files: manifest,
             fingerprint: Files.sha256(evidence),
             evidence: evidence,
             context: context
           }}

        false ->
          {:error, :evidence_too_large}
      end
    end
  end

  defp metadata(row), do: Map.drop(row, [:content, :staged_diff, :unstaged_diff])

  defp gather(s, t, ids, base) do
    Enum.reduce_while(ids, {:ok, %{rows: [], bytes: 0}}, fn id, {:ok, acc} ->
      with {:ok, %{mime: "text/plain"} = f} <- Files.get(s, t, id),
           true <- f.size + acc.bytes <= @budget,
           :ok <- safe(f.bytes),
           {:ok, info} <- Checkout.evidence(t, f, base),
           :ok <- safe(info.staged_diff),
           :ok <- safe(info.unstaged_diff),
           bytes =
             acc.bytes + f.size + byte_size(info.staged_diff) + byte_size(info.unstaged_diff),
           true <- bytes <= @budget do
        row = Map.put(info, :content, f.bytes)
        {:cont, {:ok, %{rows: [row | acc.rows], bytes: bytes}}}
      else
        false -> {:halt, {:error, :evidence_too_large}}
        {:error, why} -> {:halt, {:error, why}}
        _ -> {:halt, {:error, :unsupported_format}}
      end
    end)
  end

  defp context(s, t, req) do
    with {:ok, spec} <- spec(s, t, req["spec_id"]) do
      values = %{constraints: req["constraints"], test_excerpt: req["test_excerpt"], spec: spec}
      text = Jason.encode!(values)

      if byte_size(text) <= @context and safe(text) == :ok,
        do: {:ok, values},
        else: {:error, :invalid_evidence}
    end
  end

  defp spec(_, _, nil), do: {:ok, nil}

  defp spec(s, t, id) do
    with {:ok, record} <- Spec.lookup(s, id),
         true <- record.project_id == t.project_id,
         {:ok, text} <- Spec.verify(s, record) do
      {:ok, %{text: text, revision: record.source_revision, digest: record.digest}}
    else
      false -> {:error, :stale_spec}
      {:error, reason} -> {:error, reason}
    end
  end

  defp safe(value) when is_binary(value) do
    if Regex.match?(@secret, value), do: {:error, :sensitive_evidence}, else: :ok
  end

  @doc """
  Whether a stored review is stale: its commit moved or a reviewed file
  changed. A git or file fault keeps its own code, never reads as stale.
  """
  @spec stale(map(), map(), map()) :: {:ok, boolean()} | {:error, term()}
  def stale(s, t, r) when is_map(s) and is_map(t) and is_map(r) do
    case Checkout.head(t.root) do
      {:ok, base} when base == r.base -> any_changed(s, t, base, r.manifest)
      {:ok, _moved} -> {:ok, true}
      {:error, reason} -> {:error, reason}
    end
  end

  defp any_changed(s, t, base, manifest) do
    Enum.reduce_while(manifest, {:ok, false}, fn stored, unchanged ->
      case changed(s, t, base, stored) do
        {:ok, false} -> {:cont, unchanged}
        answer -> {:halt, answer}
      end
    end)
  end

  defp changed(s, t, base, %{"name" => name, "sha256" => digest} = stored) do
    with {:ok, bytes} <- Files.verified(s, t, name, digest),
         file = %{relative: name, bytes: bytes, size: byte_size(bytes), sha256: digest},
         {:ok, current} <- Checkout.evidence(t, file, base) do
      {:ok, stored != Map.new(metadata(current), fn {k, v} -> {Atom.to_string(k), v} end)}
    else
      {:error, :file_changed} -> {:ok, true}
      {:error, reason} -> {:error, reason}
    end
  end

  defp changed(_, _, _, _), do: {:ok, true}
end
