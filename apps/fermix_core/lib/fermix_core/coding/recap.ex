defmodule FermixCore.Coding.Recap do
  @moduledoc """
  A recap in words: what a session's agent answered, made fit to keep, what
  its next question carries of it (`Executor.RecapQuestion`), and the form a
  computer sends it home in (`Store.Recaps`, `Memory.Repo.CodingRecaps`).

  An agent's words are kept as they are but for Markdown's marks, and for
  secrets, which are taken out before a recap leaves the computer that made
  it. None is shortened: an answer that runs away is refused as it is read.
  """
  alias FermixCore.Management.Text

  # The most characters of a title, the most bytes of a branch, which is a Git
  # name, and the most bytes of one change, its words escaped.
  @title 640
  @branch 255
  @change_bytes 131_072
  @seconds 0..9_007_199_254_740_991

  # What a change waiting from before the drops were counted stands for.
  @never_dropped 0

  # The bytes of settled lines the next question carries, the newest: enough
  # that an agent does not write them again.
  @shown_bytes 16_384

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

  @type t :: %{text: String.t(), settled: [String.t()], next_step: String.t() | nil}
  @typedoc "What the next question carries. `older` counts the lines too old to be shown."
  @type last :: %{
          text: String.t(),
          next_step: String.t() | nil,
          at: integer(),
          settled: [%{text: String.t(), at: integer()}],
          older: %{count: pos_integer(), until: integer()} | nil
        }

  @doc """
  An agent's whole answer in the words that are kept, before it is read for its
  parts: a secret can stretch over lines, and each settled line is a part.
  """
  @spec clean(String.t()) :: String.t()
  def clean(answer) when is_binary(answer) do
    answer
    |> String.replace_invalid()
    |> hidden()
    |> String.replace(~r/[\x00-\x08\x0B-\x1F\x7F]/, "")
    |> String.replace(~r/^[ \t]*```\w*[ \t]*$/m, "")
    |> String.replace(~r/`+([^`\n]+)`+/, "\\1")
    |> String.replace(~r/\*\*(\S(?:[^*\n]*\S)?)\*\*/, "\\1")
    |> String.trim()
  end

  defp hidden(text),
    do: Enum.reduce(@tokens, Text.scrub_secrets(text), &String.replace(&2, &1, @hidden))

  @doc """
  The recap an agent just gave over the `last` one: what its next question
  carries, and which of its settled lines are new. A line that is already there
  word for word is no new one, and only the newest are carried, one at least,
  with how many older ones there are.
  """
  @spec added(last() | nil, t(), integer()) ::
          {last(), [String.t()]}
  def added(last, %{text: text, next_step: next, settled: said}, now)
      when (is_map(last) or is_nil(last)) and is_integer(now) do
    before = if last, do: last.settled, else: []
    known = MapSet.new(before, &same(&1.text))
    new = said |> Enum.uniq_by(&same/1) |> Enum.reject(&(same(&1) in known))
    {shown, left} = newest(before ++ Enum.map(new, &%{text: &1, at: now}))
    older = older(last && last.older, left)
    {%{text: text, next_step: next, at: now, settled: shown, older: older}, new}
  end

  defp same(line),
    do: line |> String.downcase() |> String.replace(~r/[\s.]+/, " ") |> String.trim()

  # The newest lines that fit, or the newest alone, the oldest of them first,
  # and the ones before.
  defp newest([]), do: {[], []}

  defp newest(lines) do
    sizes = lines |> Enum.reverse() |> Enum.scan(0, &(byte_size(&1.text) + &2))
    shown = max(Enum.count(sizes, &(&1 <= @shown_bytes)), 1)
    lines |> Enum.split(length(lines) - shown) |> then(fn {left, shown} -> {shown, left} end)
  end

  defp older(before, []), do: before

  defp older(before, left) do
    count = if before, do: before.count, else: 0
    %{count: count + length(left), until: List.last(left).at}
  end

  @doc "What the next question carries, as a computer's store keeps it."
  @spec to_kept(last()) :: String.t()
  def to_kept(last) when is_map(last), do: Jason.encode!(last)

  @doc "What `to_kept/1` wrote, read back, nil before a first recap."
  @spec from_kept(String.t() | nil) ::
          {:ok, last() | nil} | {:error, :invalid_recap}
  def from_kept(nil), do: {:ok, nil}

  def from_kept(json) when is_binary(json) do
    case Jason.decode(json, keys: :atoms!) do
      {:ok, %{text: _, next_step: _, at: _, settled: _, older: _} = last} -> {:ok, last}
      _ -> {:error, :invalid_recap}
    end
  end

  @doc """
  The fields of a change's recap (`Store.Recaps`), as the home reads them:
  `title`, `project_id`, `drops`, how often the home had dropped this computer's
  recaps of that project, nil when it keeps none, and with an answer `text`, `next_step`,
  `settled`, the lines that are new, `branch`, `made_at` and `covers`, the end of
  the turn it covers. A change that brings no answer has no `text`.
  """
  @spec read(term()) :: {:ok, map()} | {:error, :invalid_change}
  def read(json) when is_binary(json) and byte_size(json) <= @change_bytes do
    with {:ok, %{"title" => title, "project_id" => project} = fields} <- Jason.decode(json),
         drops = Map.get(fields, "drops", @never_dropped),
         true <- titled?(title) and named?(project) and (is_nil(drops) or drops in @seconds),
         {:ok, answer} <- answer(fields) do
      {:ok, Map.merge(answer, %{title: title, project_id: project, drops: drops})}
    else
      _ -> {:error, :invalid_change}
    end
  end

  def read(_other), do: {:error, :invalid_change}

  defp answer(%{"text" => text, "made_at" => made, "covers" => covers} = f) do
    settled = Map.get(f, "settled", [])

    if said?(text) and is_list(settled) and (is_nil(f["next_step"]) or said?(f["next_step"])) and
         Enum.all?(settled, &said?/1) and made in @seconds and covers in @seconds and
         branch?(f["branch"]) do
      {:ok,
       %{
         text: text,
         next_step: f["next_step"],
         settled: settled,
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

  defp said?(text), do: is_binary(text) and text != "" and String.valid?(text)
  defp titled?(text), do: said?(text) and String.length(text) <= @title

  defp named?(nil), do: true
  defp named?(id), do: is_binary(id) and byte_size(id) in 1..128

  defp branch?(nil), do: true
  defp branch?(name), do: is_binary(name) and byte_size(name) in 1..@branch
end
