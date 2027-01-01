defmodule FermixCore.Coding.Executor.CodexUsage do
  @moduledoc """
  What is left of the owner's plan with Codex, read from its app server's own answer, which it
  fetches from OpenAI with no model called. Of that answer only the windows of each meter are
  read, and what it says of going on past a full one.

  The same is read of the note its app server sends unasked as the numbers change (`note/1`),
  which has one meter of the answer. That note is known from Codex's own schema alone.
  """

  alias FermixCore.Coding.Executor.CodexRPC
  alias FermixCore.Coding.Usage

  @method "account/rateLimits/read"
  # The meter of the plan's ordinary use, which counts for every model.
  @plan "codex"
  @windows ~w(primary secondary)

  @doc "The limits Codex says the plan has (`c:FermixCore.Coding.Harness.usage/2`)."
  @spec ask(Path.t(), keyword()) :: {:ok, [Usage.limit()]} | {:error, {String.t(), term()}}
  def ask(program, opts) when is_binary(program) and is_list(opts) do
    # Its one call after initialize.
    session = Keyword.put(opts, :timeout_ms, CodexRPC.session_ms(0, 1))

    case CodexRPC.open(program, session) do
      {:ok, conn} -> read(conn)
      {:error, reason} -> {:error, {"open", reason}}
    end
  end

  # A failed exchange decides the question before its close does.
  defp read(conn) do
    result = CodexRPC.call(conn, 2, @method, %{})
    closed = CodexRPC.close(conn)

    with {:result, {:ok, answer, _conn}} <- {:result, result},
         {:close, :ok} <- {:close, closed},
         {:result, {:ok, limits}} <- {:result, limits(answer)} do
      {:ok, limits}
    else
      {:result, {:error, reason}} -> {:error, {@method, reason}}
      {:close, {:error, reason}} -> {:error, {"close", reason}}
    end
  end

  @doc "The limits in its answer: each window of the plan's meter, then those of the others."
  @spec limits(term()) :: {:ok, [Usage.limit()]} | {:error, :unknown_form}
  def limits(%{"rateLimitsByLimitId" => %{@plan => plan} = meters} = answer) do
    others = for {_id, meter} <- Enum.sort(Map.delete(meters, @plan)), do: {meter, :one, nil}
    # Whether ordinary use is let through is said of the plan's own meter.
    all = [{plan, :every, answer["ordinaryUsageAllowed"]} | others]
    Usage.each(for(meter <- all, window <- @windows, do: {meter, window}), &limit/1)
  end

  def limits(_none), do: {:error, :unknown_form}

  @doc """
  The limits in the note it sends unasked (`c:FermixCore.Coding.Harness.usage_note/1`): each window
  of its one meter. Codex calls it sparse: a member that is null is one it does not say. So a
  full window is left out where the note does not say what comes after it.
  """
  @spec note(map()) :: [Usage.limit()]
  def note(%{"rateLimits" => %{"limitId" => id} = meter}) when is_binary(id) do
    counts_for = if id == @plan, do: :every, else: :one

    for window <- @windows,
        {:ok, limit} <- [limit({{meter, counts_for, nil}, window})],
        limit.used < 100 or ending?(meter),
        do: limit
  end

  def note(none) when is_map(none), do: []

  defp ending?(meter),
    do:
      is_binary(meter["rateLimitReachedType"]) or meter["spendControlReached"] == true or
        is_map(meter["credits"])

  defp limit({{%{} = meter, counts_for, allowed}, window}) do
    with {:ok, model} <- model(counts_for, meter),
         {:ok, minutes, share, at} <- window(meter, window),
         {:ok, used} <- Usage.share(share),
         {:ok, at} <- Usage.time(at) do
      mark = mark(used, meter, allowed)
      {:ok, Usage.limit(%{minutes: minutes, model: model, used: used, opens_at: at, mark: mark})}
    end
  end

  defp limit(_unknown), do: :error

  defp model(:every, _meter), do: {:ok, nil}

  # One that Codex gives no name is for something it does not say.
  defp model(:one, %{"limitName" => nil}), do: :none

  # Its name is for people. The slug beside it is the model whose name and efforts describe the
  # meter, not one that the meter counts for, so neither says which rows of the menu it holds.
  defp model(:one, meter) do
    with {:ok, label} <- Usage.label(meter["limitName"]), do: {:ok, %{label: label, names: []}}
  end

  defp window(meter, name) do
    case Map.fetch(meter, name) do
      {:ok, nil} ->
        :none

      {:ok, %{"usedPercent" => share, "windowDurationMins" => minutes} = window}
      when is_integer(minutes) and minutes > 0 ->
        {:ok, minutes, share, window["resetsAt"]}

      _unknown ->
        :error
    end
  end

  defp mark(100, meter, allowed), do: if(stopped?(meter, allowed), do: :used_up, else: :close)
  defp mark(used, _meter, _allowed), do: Usage.mark(used)

  # Codex's own word that it will not go on, or that it will, goes before its credits.
  defp stopped?(%{"rateLimitReachedType" => why}, _allowed) when is_binary(why), do: true
  defp stopped?(_meter, true), do: false
  defp stopped?(meter, _allowed), do: not credits?(meter["credits"], meter["spendControlReached"])

  defp credits?(_credits, true), do: false

  defp credits?(%{} = credits, _spend),
    do: credits["hasCredits"] == true or credits["unlimited"] == true

  defp credits?(_none, _spend), do: false
end
