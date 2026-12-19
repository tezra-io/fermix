defmodule FermixCore.Coding.BriefEvidence do
  @moduledoc """
  A brief is extractive. A model may select a statement, never change its
  attribution, source, wording or revision. Local redaction keeps a source's
  plain sentences and leaves out code, raw output, paths, links, secrets,
  commands and anything it cannot classify; a source with nothing left
  stays out. The original task and turn handles remain on the execution
  computer.
  """

  alias FermixCore.Coding.Executor.Native

  @max 384
  # Words, numbers and ordinary punctuation only: a sentence holding a path,
  # link, inline code, markup or an identifier is left out whole.
  @plain ~r/\A[\p{L}\p{M}\p{N} .,;:'’"“”!?()%&+–—-]+\z/u
  @unsafe ~r/(?:\b(?:ignore|disregard|overrid[e]|instructions?|password|passwd|secret|credential|token|bearer|api.?key|private.?key|cookie)\b|\b(?:system|assistant|developer|user)\s*:|\bsystem prompt\b|[a-z0-9-]{24,}|\d{6,}|\b(?:sk|ghp|xoxb|xoxp)-)/iu
  @command ~r/\A(?:\$\s*)?(?:sudo|curl|wget|npm|npx|yarn|pnpm|git|bash|sh|zsh|python3?|pip3?|ssh|scp|chmod|chown|rm|mv|cp|eval|cd|ls|cat|make|mix|cargo|go|docker|kubectl|brew)\s/u
  @fence ~r/^[ \t]*(?:```|~~~).*?^[ \t]*(?:```|~~~)[^\n]*$/msu
  @marker ~r/\A(?:[-*+•]\s+|\d{1,3}[.)]\s+|\#{1,6}\s+|>\s*)/u

  @doc "Whether `text` is already a redacted statement: redaction leaves it as it is."
  @spec safe?(term()) :: boolean()
  def safe?(text) when is_binary(text) and byte_size(text) in 4..@max,
    do: excerpt(text) == String.trim(text)

  def safe?(_), do: false

  @doc """
  The plain sentences of `text`, in order and joined by a space, within
  #{@max} bytes; nil when none is left. Fenced code goes first, then each
  line that is a command, then each sentence that is not plain or reads as
  a secret or an instruction to a model.
  """
  @spec excerpt(term()) :: String.t() | nil
  def excerpt(text) when is_binary(text) do
    if String.valid?(text) do
      text
      |> String.replace(@fence, "\n")
      |> String.split(~r/\R/u)
      |> Enum.flat_map(&sentences/1)
      |> Enum.filter(&statement?/1)
      |> bounded()
    end
  end

  def excerpt(_), do: nil

  defp sentences(line) do
    line = line |> String.trim() |> String.replace(@marker, "") |> String.replace("**", "")

    if Regex.match?(@command, line),
      do: [],
      else: line |> String.split(~r/(?<=[.!?])\s+/u, trim: true) |> Enum.map(&String.trim/1)
  end

  defp statement?(s) do
    byte_size(s) in 4..@max and Regex.match?(~r/\p{L}/u, s) and Regex.match?(@plain, s) and
      not Regex.match?(@unsafe, s)
  end

  defp bounded(sentences) do
    kept =
      Enum.reduce_while(sentences, [], fn s, acc ->
        if byte_size(Enum.join([s | acc], " ")) <= @max,
          do: {:cont, [s | acc]},
          else: {:halt, acc}
      end)

    if kept != [], do: kept |> Enum.reverse() |> Enum.join(" ")
  end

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

  @doc """
  The facts to publish: the selection, verified against the job's evidence,
  led by the owner's correction. Only the owner replaces a correction, by
  correcting the brief again or forgetting it; no synthesis drops it.
  """
  @spec facts(map(), list()) :: {:ok, list()} | {:error, atom()}
  def facts(job, selected) when is_map(job) and is_list(selected) and length(selected) in 1..6 do
    evidence = Enum.map(job["sources"], &Map.take(&1, ~w(id kind text)))

    if Enum.uniq(selected) == selected and Enum.all?(selected, &(&1 in evidence)) do
      {:ok, protect(job["correction"], selected)}
    else
      {:error, :invalid_evidence}
    end
  end

  def facts(_, _), do: {:error, :invalid_evidence}

  defp protect(nil, selected), do: selected

  defp protect(decision, selected),
    do: Enum.take(Enum.uniq([Map.take(decision, ~w(id kind text)) | selected]), 6)
end
