defmodule FermixCore.Coding.Executor.ReplayHistory do
  @moduledoc """
  The history of a session whose harness has no file of it for Fermix to read, as its program
  says it again (`FermixCore.Coding.Executor.ProgramSessions.replay/3`). Its harness
  (`FermixCore.Coding.Harness`) hands on the session, and says what its program is started
  with (`args`).

  The newest page is of a copy made for it, and what is before it comes from that copy
  (`FermixCore.Coding.Executor.ReplayReader`). No file grows as the session goes on, so there
  is no tail: an app that has the session open reads its newest page again.

  A turn that Fermix runs in the session is left out of its history until it ended. All of it
  is in its own view, and the program tells another reader that a step which still runs
  failed.

  A copy is one start of the program in the session's folder, and whatever starts there asks
  first whether the folder's startup files wait for the owner, as a turn does. So whoever
  reads says how that is asked (`before_launch` of the options, a function of the session's
  checkout: `FermixCore.Coding.Executor.ConfigReview.before_launch/2`), and no copy is made
  where it refuses. What a copy there is holds is read without a start.

  A record can stand for something else where it is alone in its turn: a program may say nothing
  of what it did at a command of its own. What it then stands for is its harness's to say
  (`unanswered` of the options, a function of the record). Without that it is what it is.
  """
  alias FermixCore.Coding.Executor.HistoryPage
  alias FermixCore.Coding.Executor.HistoryRecord
  alias FermixCore.Coding.Executor.ProgramSessions
  alias FermixCore.Coding.Executor.ReplayReader
  alias FermixCore.Coding.Store.Segments

  # How many records are taken at a time for a page. Not each of them shows something.
  @step 50

  @doc "The page that ends at `from` (`c:FermixCore.Coding.Harness.page/4`)."
  @spec page(map(), map() | nil, pos_integer(), [String.t()], keyword()) ::
          {:ok, HistoryPage.t(), map() | nil} | {:error, term()}
  def page(session, from, limit, args, opts)
      when is_map(session) and is_integer(limit) and limit > 0 and is_list(args) do
    with {:ok, place, part} <- place(from),
         {:ok, reader} <- reader(session, place, args, opts),
         do: filled(reader, place, session, {HistoryPage.new(), part}, limit)
  end

  defp place(nil), do: {:ok, nil, nil}

  defp place(%{"at" => [at, _id] = place, "part" => part})
       when is_integer(at) and is_integer(part),
       do: {:ok, place, part}

  defp place(_another), do: {:error, :stale_page}

  # Such a program names no session that another one started for itself.
  defp reader(%{helper: use}, _place, _args, _opts) when is_binary(use),
    do: {:error, :history_unavailable}

  defp reader(session, nil, args, opts),
    do: ReplayReader.newest(key(session), copy(session, args, opts), opts)

  defp reader(session, _place, args, opts),
    do: ReplayReader.kept(key(session), copy(session, args, opts), opts)

  defp key(session), do: Map.take(session, [:agent, :native_id, :cwd])

  # Every read names how a start is asked for, also one that the copy there is answers.
  defp copy(%{root: root} = session, args, opts) when is_binary(root) do
    asked = key(session)
    before_launch = Keyword.fetch!(opts, :before_launch)
    unanswered = Keyword.get(opts, :unanswered, & &1)

    fn ->
      with :ok <- before_launch.(root),
           {:ok, records} <- ProgramSessions.replay(asked, args, opts),
           do: {:ok, entries(records, unanswered)}
    end
  end

  # The newest first. A turn runs from what the owner asked to what they asked next.
  defp entries(records, unanswered) do
    records
    |> Enum.chunk_while([], &turns/2, &turned/1)
    |> Enum.map(&alone(&1, unanswered))
    |> Enum.flat_map(&named/1)
    |> Enum.reverse()
    |> waiting()
  end

  defp alone([record], unanswered), do: [unanswered.(record)]
  defp alone(turn, _unanswered), do: turn

  defp named(turn) do
    name = name(turn)

    for record <- turn,
        do: %{place: [record["at"], record["id"]], record: record, turn: name, waits?: false}
  end

  # What was asked last waits for its answer, if it is the last thing there is.
  defp waiting([newest | older]), do: [%{newest | waits?: asks?(newest.record)} | older]
  defp waiting([]), do: []

  defp turns(record, [_ | _] = turn) do
    if asks?(record), do: {:cont, Enum.reverse(turn), [record]}, else: {:cont, [record | turn]}
  end

  defp turns(record, []), do: {:cont, [record]}

  defp turned([]), do: {:cont, []}
  defp turned(turn), do: {:cont, Enum.reverse(turn), []}

  # A turn has the name its driver gave it as it ran: that of the first thing the program
  # said in it. One the program never answered has the name of what was asked.
  defp name(turn) do
    said = Enum.find(turn, &(&1["id"] && not asks?(&1)))
    (said || hd(turn))["id"]
  end

  defp asks?(record), do: record["role"] == "user"

  # The way back through the copy, until the page is full or the session starts.
  defp filled(reader, place, session, {page, part}, limit) do
    with {:ok, entries, next} <- ReplayReader.back(reader, place, @step) do
      case taken(entries, session, {page, part}, limit) do
        {nil, page} when is_nil(next) -> {:ok, page, nil}
        {nil, page} -> filled(reader, next, session, {page, nil}, limit)
        {place, page} -> {:ok, page, place}
      end
    end
  end

  defp taken([], _session, {page, _part}, _limit), do: {nil, page}

  defp taken([entry | older], session, {page, part}, limit) do
    shown = shown(session, entry)
    # The page before this one had the last items of this record.
    shown = if part, do: Enum.take(shown, part), else: shown

    case HistoryPage.take(page, shown, nil, limit) do
      {0, page} -> taken(older, session, {page, nil}, limit)
      {left, page} -> {%{at: entry.place, part: left}, page}
    end
  end

  defp shown(session, entry) do
    if runs?(session, entry) do
      []
    else
      session
      |> HistoryRecord.items(entry.record, entry.place)
      |> HistoryPage.in_turn(Segments.reference(session.task_id, entry.turn))
    end
  end

  # The program gives a turn its name with its first answer, so before that the turn that runs
  # is told by what waits for one.
  defp runs?(%{active_turn_id: id} = session, entry) when is_binary(id),
    do: entry.waits? or entry.turn == session.native_turn

  defp runs?(_session, _entry), do: false

  @doc "The record a page named (`c:FermixCore.Coding.Harness.record/3`)."
  @spec record(map(), term(), [String.t()], keyword()) :: {:ok, map()} | {:error, term()}
  def record(session, [at, _id] = place, args, opts) when is_integer(at) and is_list(args) do
    with {:ok, reader} <- reader(session, place, args, opts),
         {:ok, [entry], _next} <- ReplayReader.back(reader, place, 1),
         do: {:ok, entry.record}
  end

  def record(_session, _place, _args, _opts), do: {:error, :stale_page}
end
