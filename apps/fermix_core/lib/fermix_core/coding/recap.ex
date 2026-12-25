defmodule FermixCore.Coding.Recap do
  @moduledoc """
  A recap in words: what a session's agent answered, made fit to keep, and
  the form a computer sends it home in (`Store.Recaps`,
  `Memory.Repo.CodingRecaps`).

  An agent's words are kept as they are but for secrets, which are taken out
  before a recap leaves the computer that made it, and for their length.
  """
  alias FermixCore.Management.Text

  # The most characters kept of a recap, of its next step and of a title, and
  # the most bytes of a branch, which is a Git name.
  @text 1_200
  @next_step 300
  @title 640
  @branch 255
  @seconds 0..9_007_199_254_740_991

  # Tokens that are secret whatever stands before them. `Text.scrub_secrets/1`
  # takes out what a name or a header gives away; an agent can also quote a
  # bare one.
  @tokens [
    ~r/-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(?:-----END [A-Z ]*PRIVATE KEY-----|\z)/s,
    ~r/\b(?:sk|pk|rk)[-_](?:[A-Za-z0-9]+[-_])*[A-Za-z0-9]{16,}\b/,
    ~r/\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|glpat-[A-Za-z0-9_-]{16,})/,
    ~r/\bxox[a-z]-[A-Za-z0-9-]{10,}/,
    ~r/\b(?:AKIA|ASIA)[A-Z0-9]{16}\b/,
    ~r/\bAIza[A-Za-z0-9_-]{30,}/,
    ~r/\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]*/
  ]
  @hidden "[REDACTED]"

  @type t :: %{text: String.t(), next_step: String.t() | nil}

  @doc "An agent's answer as it is kept, or why there is none to keep."
  @spec clean(String.t(), String.t() | nil) :: {:ok, t()} | {:error, :empty_recap}
  def clean(text, next_step \\ nil)
      when is_binary(text) and (is_binary(next_step) or is_nil(next_step)) do
    case words(text, @text) do
      nil -> {:error, :empty_recap}
      kept -> {:ok, %{text: kept, next_step: next_step && words(next_step, @next_step)}}
    end
  end

  defp words(text, most) do
    text =
      text
      |> String.replace_invalid()
      |> hidden()
      |> String.replace(~r/[\x00-\x08\x0B-\x1F\x7F]/, "")
      |> String.trim()

    if text != "", do: shortened(text, most)
  end

  defp hidden(text),
    do: Enum.reduce(@tokens, Text.scrub_secrets(text), &String.replace(&2, &1, @hidden))

  # Cut at a word, with the cut shown.
  defp shortened(text, most) do
    if String.length(text) <= most,
      do: text,
      else: (text |> String.slice(0, most - 1) |> String.replace(~r/\s+\S*\z/, "")) <> "…"
  end

  @doc """
  The fields of a change's recap (`Store.Recaps`), as the home reads them:
  `title`, `project_id`, and with an answer `text`, `next_step`, `branch`,
  `made_at` and `covers`, the end of the turn it covers. A change that brings
  no answer has no `text`.
  """
  @spec read(term()) :: {:ok, map()} | {:error, :invalid_change}
  def read(json) when is_binary(json) do
    with {:ok, %{"title" => title, "project_id" => project} = fields} <- Jason.decode(json),
         true <- said?(title, @title) and named?(project),
         {:ok, answer} <- answer(fields) do
      {:ok, Map.merge(answer, %{title: title, project_id: project})}
    else
      _ -> {:error, :invalid_change}
    end
  end

  def read(_other), do: {:error, :invalid_change}

  defp answer(%{"text" => text, "made_at" => made, "covers" => covers} = f) do
    if said?(text, @text) and (is_nil(f["next_step"]) or said?(f["next_step"], @next_step)) and
         made in @seconds and covers in @seconds and branch?(f["branch"]) do
      {:ok,
       %{
         text: text,
         next_step: f["next_step"],
         branch: f["branch"],
         made_at: made,
         covers: covers
       }}
    else
      {:error, :invalid_change}
    end
  end

  defp answer(fields) when not is_map_key(fields, "text"), do: {:ok, %{}}
  defp answer(_partial), do: {:error, :invalid_change}

  defp said?(text, most),
    do: is_binary(text) and String.valid?(text) and String.length(text) in 1..most

  defp named?(nil), do: true
  defp named?(id), do: is_binary(id) and byte_size(id) in 1..128

  defp branch?(nil), do: true
  defp branch?(name), do: is_binary(name) and byte_size(name) in 1..@branch
end
