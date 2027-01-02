defmodule FermixCore.Coding.Executor.AntigravityUsage do
  @moduledoc """
  What is left of the owner's plan with Antigravity, as `agy usage --json` says, which calls no
  model. It gives the share left of each family of models, and only that and its times are read.
  """

  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Usage

  @minutes %{"weekly" => 10_080}

  # Started for one answer, agy also looks for a new agy and installs it. Fermix never updates a
  # CLI by itself, so this start says so in agy's own switch.
  @no_update %{"AGY_CLI_DISABLE_AUTO_UPDATE" => "true"}

  @doc """
  The limits Antigravity says the plan has (`c:FermixCore.Coding.Harness.usage/2`). Each model it
  runs is of one of the families it has them for, so they cover every model between them.
  """
  @spec ask(Path.t(), keyword()) :: {:ok, Usage.answer()} | {:error, {String.t(), term()}}
  def ask(program, opts) when is_binary(program) and is_list(opts) do
    with {:ok, spec} <- Native.setup("antigravity", program, ["usage", "--json"], opts),
         spec = Map.update!(spec, :env, &Map.merge(&1, @no_update)),
         {:ok, ended} <- Native.run(spec, opts),
         {:ok, limits} <- read(ended) do
      {:ok, {:labels_cover_all, limits}}
    else
      {:error, reason} -> {:error, {"usage", reason}}
    end
  end

  # What it wrote can hold the name of an account, so none of it goes with a reason.
  defp read(%{exit: 0, stdout: said, truncated?: false}) do
    case Jason.decode(said) do
      {:ok, answer} -> limits(answer)
      {:error, _said} -> {:error, :unreadable_answer}
    end
  end

  defp read(_ended), do: {:error, :unreadable_answer}

  @doc "The limits in its answer, by the families it has them for."
  @spec limits(term()) :: {:ok, [Usage.limit()]} | {:error, :unknown_form}
  def limits(%{
        "status" => "SUCCESS",
        "command" => %{"name" => "usage", "data" => %{"groups" => groups}}
      })
      when is_list(groups),
      do: groups |> Enum.flat_map(&buckets/1) |> Usage.each(&limit/1)

  def limits(_none), do: {:error, :unknown_form}

  defp buckets(%{"name" => family, "buckets" => buckets}) when is_list(buckets),
    do: Enum.map(buckets, &{family, &1})

  defp buckets(_unknown), do: [:unknown]

  defp limit({family, %{"window" => window, "remaining_fraction" => left} = bucket})
       when is_number(left) and left >= 0 and left <= 1 do
    with {:ok, label} <- Usage.label(family),
         {:ok, minutes} <- Map.fetch(@minutes, window),
         {:ok, at} <- Usage.time(bucket["reset_time"]) do
      used = used(left)
      mark = if left == 0, do: :used_up, else: Usage.mark(used)
      # It names a family, and no model of it.
      model = %{label: label, names: []}
      {:ok, Usage.limit(%{minutes: minutes, model: model, used: used, opens_at: at, mark: mark})}
    end
  end

  defp limit(_unknown), do: :error

  # What is left is rounded up, so that a little left never reads as none. Its own share has a
  # binary fraction's error (0.07 is 7.000000000000001 of 100), which is taken off first.
  defp used(left), do: 100 - ceil(Float.round(left * 100.0, 6))
end
