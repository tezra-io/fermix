defmodule FermixCore.Harness.SessionOutcome do
  @moduledoc """
  The words for how a run that went through Code ended (`rail` `code`), made in this one place
  for all who say it: the message of its chat or its job (`Harness.Delivery`), the next turn of
  its chat's agent (`Harness.Continuation`) and the tool that reads one run
  (`Tools.HarnessSupport`). It reads nothing: each gives it the home's row of the run and the
  report its turn left (`Artifacts.read_report/1`).

  What it says is in three parts. What came from outside is the run's reply, or its harness's
  words for a failure with the limits of the plan (`outside`), and below that the steps that were
  refused in its turn, each in its harness's words (`steps`). Each reader marks both as it marks
  an adapter's, and may cut the first, which can be long. The rest (`facts`) is Fermix's own, and
  no line of it repeats a word of the report but a number. The report is from outside too, so what
  is not as Code writes it (`Coding.Executor.OneShot`) is left out (`parts/1`).

  Whether the run's turn began (`began/1`) decides the most. One that never did left nothing
  behind, and one that did has a session in Code to look at.
  """

  alias FermixCore.Clock
  alias FermixCore.Coding.Executor.OneShot
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Pages
  alias FermixCore.Coding.Usage
  alias FermixCore.Harness.SignIn

  @ended ~w(completed failed cancelled interrupted)
  @nothing "Nothing was started."
  @half_done "The work may be half done."
  @not_again "Nothing starts again by itself."
  @may_be_done "It may have finished."
  @lost "Fermix lost track of it, and cannot tell how it ended."

  @typedoc "Whether the run's turn began, where the home can tell."
  @type began :: :yes | :no | :unknown

  @typedoc "What a report adds to the row, each part only where the report has it."
  @type parts :: %{
          optional(:model) => String.t(),
          optional(:limit_minutes) => pos_integer(),
          optional(:limits) => [map()],
          optional(:plan_unread) => true,
          optional(:refused) => map()
        }

  @doc """
  Whether `row` is of a run that went through Code and ended there. One that is at work has no
  outcome yet, and one that was blocked never got as far as Code.
  """
  @spec ended?(map()) :: boolean()
  def ended?(%{rail: "code", status: status}), do: status in @ended
  def ended?(row) when is_map(row), do: false

  @doc """
  Whether the turn of the run began. The home keeps when it heard of it (`Ledger.began/4`), and
  Fermix's sentence for why there was none (`never_began/1`). It has neither of a run whose own
  process was lost or got no answer.
  """
  @spec began(map()) :: began()
  def began(%{first_event_at: %DateTime{}}), do: :yes
  def began(%{diagnostics_tail: why}) when is_binary(why), do: :no
  def began(row) when is_map(row), do: :unknown

  @doc """
  Why the run of that record (`Ledger.record/2`) ended without a turn, for its row. Nil where it
  had one, and for a word Code has no sentence for.
  """
  @spec never_began(map()) :: String.t() | nil
  def never_began(%{turn_id: nil, status: "failed", outcome: word}) when is_binary(word) do
    if said = Protocol.refusal(word), do: "#{said} #{@nothing}"
  end

  def never_began(%{turn_id: nil, status: "cancelled"}),
    do: "It was stopped before it began. #{@nothing}"

  def never_began(%{turn_id: nil, status: "interrupted"}),
    do: "Fermix stopped before it began. #{@nothing} #{@not_again}"

  def never_began(record) when is_map(record), do: nil

  @doc "What `report` adds to the row of its run, of which all that is not as Code writes it is left out."
  @spec parts(map() | nil) :: parts()
  def parts(nil), do: %{}

  def parts(report) when is_map(report) do
    for {name, value} <- report, {part, true} <- [part(name, value)], into: %{}, do: {part, value}
  end

  defp part("model", name), do: {:model, match?({:ok, _name}, Usage.label(name))}
  defp part("limit_minutes", n), do: {:limit_minutes, is_integer(n) and n > 0}
  defp part("limits", lines), do: {:limits, Usage.lines?(lines)}
  defp part("plan_unread", unread?), do: {:plan_unread, unread? == true}
  # How many steps were refused by whom, and the last of them.
  defp part("refused", refused), do: {:refused, OneShot.refused?(refused)}
  defp part(_other, _value), do: nil

  @doc """
  How the run of `row` ended, in its parts, "" for one with nothing in it. `text` is its result
  text, which only one that completed has. `opts` are those of `SignIn.run_note/2` and of
  `Clock.stated_instant/2`.
  """
  @spec told(map(), String.t() | nil, map() | nil, keyword()) ::
          %{outside: String.t(), steps: String.t(), facts: String.t()}
  def told(row, text, report, opts \\ []) when is_map(row) and is_list(opts) do
    left = parts(report)

    %{
      outside: lines(outside(row, text, left, opts)),
      steps: lines(steps(row, left)),
      facts:
        lines([ending(row, text, left, opts), no(row, left), plan(row, left), place(row, text)])
    }
  end

  defp lines(said), do: said |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join("\n")

  # --- what came from outside ------------------------------------------------------

  defp outside(%{status: "completed"}, text, _left, _opts), do: [text]

  defp outside(%{status: "failed"} = row, _text, left, opts) do
    if began(row) == :yes,
      do: [trimmed(row.diagnostics_tail) | Enum.map(left[:limits] || [], &limit(&1, opts))],
      else: []
  end

  defp outside(_row, _text, _left, _opts), do: []

  defp trimmed(nil), do: nil
  defp trimmed(words), do: String.trim(words)

  defp limit(%{"length" => length} = line, opts) do
    model = if line["model"], do: ", for #{line["model"]}", else: ""
    "Limit reached: #{length}#{model}." <> opens(line["opens_at"], opts)
  end

  defp opens(nil, _opts), do: ""

  # A number that is no time of any calendar is left out.
  defp opens(at, opts) do
    case DateTime.from_unix(at) do
      {:ok, time} -> " It opens again on #{Clock.stated_instant(time, opts)}."
      {:error, _no_time} -> ""
    end
  end

  # One that was stopped or got lost is told without them: they are not why.
  defp steps(%{status: status}, %{refused: %{"steps" => steps}})
       when status in ~w(completed failed),
       do: Enum.map(steps, &"Refused: #{step(&1)}")

  defp steps(_row, _left), do: []

  defp step(%{"title" => title, "detail" => detail}) do
    [title, detail] |> Enum.map(&in_a_line/1) |> Enum.reject(&(&1 == "")) |> Enum.join(": ")
  end

  defp in_a_line(text), do: text |> String.split() |> Enum.join(" ")

  # --- how it ended ------------------------------------------------------------------

  defp ending(%{status: "completed"}, text, _left, _opts) when is_binary(text), do: nil

  defp ending(%{status: "completed"}, nil, _left, _opts),
    do: "It finished, but its answer could not be kept."

  defp ending(row, _text, left, opts) do
    case {began(row), row.status} do
      {:no, _status} -> unstarted(row, SignIn.run_note(row, opts))
      {began, "failed"} -> failed(row, began, left, opts)
      {_begun, "cancelled"} -> cancelled(row.reason)
      {began, "interrupted"} -> "#{interrupted(row.reason, began)} #{@may_be_done} #{@not_again}"
    end
  end

  defp unstarted(row, ""), do: row.diagnostics_tail
  defp unstarted(_row, sign_in), do: "#{sign_in} #{@nothing}"

  defp failed(_row, _began, %{limits: _}, _opts),
    do: "The plan's limit is used up, so it stopped. #{@half_done}"

  defp failed(%{reason: "timeout"}, _began, %{limit_minutes: minutes}, _opts),
    do: "It was stopped after #{counted(minutes)}, its time limit. #{@half_done}"

  # No report: the wait for its turn to stop ran out, or the report could not be kept.
  defp failed(%{reason: "timeout"}, _began, _left, _opts),
    do: "It ran past its time limit. #{@half_done}"

  defp failed(%{reason: "incomplete_result"} = row, _began, %{refused: _}, _opts),
    do: "#{label(row)} stopped at a step that was refused. #{@half_done}"

  defp failed(%{reason: "pending_decision" = why}, _began, _left, _opts),
    do: "#{Protocol.run_failure(why)} #{@half_done}"

  defp failed(%{reason: "incomplete_result"} = row, _began, _left, _opts),
    do: "#{label(row)} ended without an answer."

  defp failed(%{reason: "signed_out"} = row, _began, _left, opts), do: SignIn.run_note(row, opts)
  # Its harness's own words say it.
  defp failed(%{diagnostics_tail: words}, :yes, _left, _opts) when is_binary(words), do: nil

  defp failed(%{reason: why}, began, _left, _opts) do
    said = if began == :yes and why != "outcome_unknown", do: Protocol.run_failure(why)
    said || "#{@lost} #{@not_again}"
  end

  defp counted(1), do: "1 minute"
  defp counted(minutes), do: "#{minutes} minutes"

  defp cancelled("owner_stop"), do: "It was stopped before it finished. #{@half_done}"

  # A run's turn loses its access in this one way: a folder's approval is not what it works by.
  defp cancelled("access_revoked"),
    do: "Code was turned off while it worked, so it was stopped. #{@half_done}"

  defp cancelled(_another), do: "It was told to stop, and Fermix could not confirm that it did."

  defp interrupted("engine_stopped", :yes), do: "Fermix stopped while it worked."

  defp interrupted(_reason, :yes),
    do: "Fermix stopped or lost track of it while it worked."

  defp interrupted(_reason, :unknown), do: @lost

  # How many steps were refused, and why.
  defp no(%{status: status}, %{refused: %{"steps" => steps} = refused})
       when status in ~w(completed failed) do
    %{"nobody" => nobody, "owner" => owner} = refused
    why = [{nobody, "nobody was there to answer"}, {owner, "the owner said no"}]
    said = for {n, why} <- why, n > 0, do: "#{were_refused(n)}, because #{why}."
    left_out = if length(steps) < nobody + owner, do: [only(length(steps))], else: []
    Enum.join(said ++ left_out, " ")
  end

  defp no(_row, _left), do: nil

  defp were_refused(1), do: "1 step was refused"
  defp were_refused(n), do: "#{n} steps were refused"

  defp only(1), do: "Only the last one is listed."
  defp only(n), do: "Only the last #{n} are listed."

  defp plan(row, %{plan_unread: true}),
    do: "Fermix could not check what is left of the plan with #{label(row)}."

  defp plan(_row, _left), do: nil

  # --- where to look -------------------------------------------------------------------

  defp place(%{status: "completed"}, text) when is_binary(text), do: nil

  defp place(row, _text) do
    case began(row) do
      :yes -> "Its session is in Code: #{session(row)}."
      :unknown -> "If it began, its session is in Code: #{session(row)}."
      :no -> nil
    end
  end

  @doc "What a notice says of the run of `row` while it works (`Harness.SessionRun`)."
  @spec stands(map(), :at_work | :waits) :: String.t()
  def stands(row, :at_work), do: "at work in Code: #{session(row)}"
  def stands(row, :waits), do: "waits for an answer in Code: #{session(row)}"

  # The session as Code's list has it, by its harness and its folder. Its title is Code's own,
  # which nobody asks for a message.
  defp session(%{cwd: cwd} = row) do
    case Pages.folder_name(cwd) do
      nil -> label(row)
      name -> "#{label(row)}, in the folder #{name}"
    end
  end

  # The row may be older than the harnesses there are.
  defp label(%{vendor: name}),
    do: if(Harnesses.member?(name), do: Harnesses.label(name), else: name)
end
