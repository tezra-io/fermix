defmodule FermixCore.Coding.BriefEvidence do
  @moduledoc """
  A brief is extractive. A model may select a short statement, never change
  its attribution, source, wording or revision. Unsupported input stays out.
  The original task and turn handles remain on the execution computer.
  """

  alias FermixCore.Coding.Native

  @plain ~r/\A[\p{L}\p{M}\p{N} .,'’!?()–—-]+\z/u
  @unsafe ~r/(?:\b(?:ignore|disregard|overrid[e]|instructions?|prompt|password|passwd|secret|credential|token|bearer|api.?key|private.?key|cookie|sudo|curl|wget|npm|git|bash|sh|zsh|python|ssh|chmod|rm|eval|system|assistant)\b|[a-z0-9_-]{24,}|\d{6,}|(?:sk|ghp|xoxb|xoxp)[_-])/iu

  @spec safe?(term()) :: boolean()
  def safe?(text) when is_binary(text) and byte_size(text) in 4..384 do
    String.valid?(text) and Regex.match?(@plain, text) and not Regex.match?(@unsafe, text) and
      Regex.match?(~r/\p{L}/u, text)
  end

  def safe?(_), do: false

  @spec excerpt(term()) :: String.t() | nil
  def excerpt(text) when is_binary(text) do
    if safe?(text), do: String.trim(text)
  end

  def excerpt(_), do: nil

  @spec source(String.t(), String.t(), pos_integer(), String.t() | nil) :: map()
  def source(kind, text, revision, turn)
      when kind in ~w(observed owner agent) and
             is_binary(text) and is_integer(revision) and revision > 0 do
    %{
      "id" => Native.id(),
      "text" => text,
      "kind" => kind,
      "revision" => revision,
      "turn_id" => turn
    }
  end

  @spec facts(map(), list()) :: {:ok, list()} | {:error, atom()}
  def facts(job, selected) when is_map(job) and is_list(selected) and length(selected) in 1..6 do
    evidence = Enum.map(job["sources"], &Map.take(&1, ~w(id kind text)))

    if Enum.uniq(selected) == selected and Enum.all?(selected, &(&1 in evidence)) do
      {:ok, protect(job["correction"], selected, job["sources"])}
    else
      {:error, :invalid_evidence}
    end
  end

  def facts(_, _), do: {:error, :invalid_evidence}

  defp protect(nil, selected, _), do: selected

  defp protect(decision, selected, sources) do
    newer =
      Enum.any?(sources, fn s ->
        s["kind"] == "owner" and s["revision"] > decision["revision"] and
          Enum.any?(selected, &(&1["id"] == s["id"]))
      end)

    if newer, do: selected, else: Enum.uniq([Map.take(decision, ~w(id kind text)) | selected])
  end
end
