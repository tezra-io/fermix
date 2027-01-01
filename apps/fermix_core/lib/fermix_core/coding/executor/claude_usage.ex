defmodule FermixCore.Coding.Executor.ClaudeUsage do
  @moduledoc """
  What is left of the owner's Claude plan, read from Claude Code's own answer: the one behind
  its `/usage`, which it gives with no model called. Of that answer only the rows of its limits
  are read, and whether paid use carries on past a full one.

  The same is read of the note it sends unasked in every turn (`note/1`), where the windows that
  the turn counted against stand in place of the rows.
  """

  alias FermixCore.Coding.Executor.ClaudeHost
  alias FermixCore.Coding.Usage

  # The length of time each group of its limits covers.
  @minutes %{"session" => 300, "weekly" => 10_080}
  @every_model ~w(session weekly_all)
  # The windows of its note that count for every model. It has more, and of one for a model it
  # does not say which.
  @windows [{"five_hour", 300}, {"seven_day", 10_080}]

  @doc "The limits Claude Code says the plan has (`c:FermixCore.Coding.Harness.usage/2`)."
  @spec ask(Path.t(), keyword()) :: {:ok, [Usage.limit()]} | {:error, {String.t(), term()}}
  def ask(program, opts) when is_binary(program) and is_list(opts) do
    with {:ok, answer} <- ClaudeHost.usage(program, opts),
         {:error, reason} <- limits(answer),
         do: {:error, {"get_usage", reason}}
  end

  @doc """
  The limits in its answer to `get_usage`. It has none for an account without a plan, or where it
  could not fetch them.
  """
  @spec limits(term()) :: {:ok, [Usage.limit()]} | {:error, :unknown_form}
  def limits(%{"rate_limits" => %{"limits" => rows} = plan}) when is_list(rows) do
    paid? = paid?(plan["extra_usage"])
    Usage.each(rows, &limit(&1, paid?))
  end

  def limits(_none), do: {:error, :unknown_form}

  @doc """
  The limits in the note it sends unasked in a turn (`c:FermixCore.Coding.Harness.usage_note/1`).
  Its scopes are left unread: they go by an ID that nothing else names.
  """
  @spec note(map()) :: [Usage.limit()]
  def note(%{"unifiedWindows" => %{} = windows} = note) do
    for {name, minutes} <- @windows,
        {:ok, limit} <- [window(windows[name], minutes, note)],
        do: limit
  end

  def note(none) when is_map(none), do: []

  defp window(%{"utilization" => share} = window, minutes, note)
       when is_number(share) and share >= 0 do
    # A share of one. Shown as its answer shows it: of 100, and rounded up.
    used = ceil(Float.round(min(share, 1) * 100.0, 6))

    with {:ok, at} <- Usage.time(window["resetsAt"]),
         {:ok, mark} <- window_mark(share >= 1, window["status"], note, used),
         do:
           {:ok,
            Usage.limit(%{minutes: minutes, model: nil, used: used, opens_at: at, mark: mark})}
  end

  defp window(_unknown, _minutes, _note), do: :error

  # That a window is full does not say that the turn was refused: the word for the whole does.
  defp window_mark(full?, status, note, _used) when full? or status == "rejected" do
    cond do
      carried_on?(note) -> {:ok, :close}
      note["status"] == "rejected" -> {:ok, :used_up}
      note["status"] in ~w(allowed allowed_warning) -> {:ok, :close}
      true -> :error
    end
  end

  defp window_mark(false, "allowed_warning", _note, _used), do: {:ok, :close}
  defp window_mark(false, _unsaid, _note, used), do: {:ok, Usage.mark(used)}

  defp carried_on?(note),
    do: note["isUsingOverage"] == true or note["overageStatus"] in ~w(allowed allowed_warning)

  # Whether the owner's paid use carries on past a full limit: it is on, and what they
  # allow for it is not spent.
  defp paid?(%{"is_enabled" => true} = extra), do: extra["spend_limit_reached"] != true
  defp paid?(_off), do: false

  defp limit(%{"kind" => kind, "group" => group, "percent" => percent} = row, paid?) do
    with {:ok, minutes} <- Map.fetch(@minutes, group),
         {:ok, used} <- Usage.share(percent),
         {:ok, at} <- Usage.time(row["resets_at"]),
         {:ok, model} <- model(kind, row["scope"]) do
      mark = mark(full?(row, used), paid?, row["severity"], used)
      {:ok, Usage.limit(%{minutes: minutes, model: model, used: used, opens_at: at, mark: mark})}
    end
  end

  defp limit(_unknown, _paid?), do: :error

  defp model(kind, nil) when kind in @every_model, do: {:ok, nil}

  defp model("weekly_scoped", %{"model" => %{"display_name" => name} = model, "surface" => nil}) do
    with {:ok, label} <- Usage.label(name),
         {:ok, names} <- names(model["id"]),
         do: {:ok, %{label: label, names: names}}
  end

  # A limit for where Claude is used, such as an app of its maker's, is for no model.
  defp model("weekly_scoped", %{"model" => nil, "surface" => surface}) when not is_nil(surface),
    do: :none

  defp model(_kind, _scope), do: :error

  # Its shown name is a family's ("Meadow" for every Meadow), so only an ID proves which model.
  defp names(nil), do: {:ok, []}
  defp names(id) when is_binary(id), do: {:ok, [id]}
  defp names(_unknown), do: :error

  # It shows a share rounded up, so the exact one beside it says whether any is left.
  defp full?(%{"percent_precise" => share}, _used) when is_number(share), do: share >= 100
  defp full?(_row, used), do: used == 100

  # Claude Code marks each limit itself, and a word of its that is new goes by the share.
  defp mark(true, paid?, _severity, _used), do: if(paid?, do: :close, else: :used_up)
  defp mark(false, _paid?, "normal", _used), do: :ok
  defp mark(false, _paid?, severity, _used) when severity in ~w(warning critical), do: :close
  defp mark(false, _paid?, _unsaid, used), do: Usage.mark(used)
end
