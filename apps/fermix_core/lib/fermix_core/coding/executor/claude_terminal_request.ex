defmodule FermixCore.Coding.Executor.ClaudeTerminalRequest do
  @moduledoc """
  A Claude Code session in the owner's terminal asks for an approval: what its
  plugin's script sends to the terminal door, from the question to what became of it
  (`TerminalDoorRouter`). It runs in the connection's own process.

  The session is the one Fermix has under the ID the request names, and its record the
  file Fermix has for that session, never one a request names: a request that names
  another is refused. Where Fermix has not listed the session yet, the list is told which
  file the request names, and judges that for itself. A request names no call either, so
  the call is looked for in the record (`RecordCalls`), which has its line about a tenth
  of a second after the request.

  A run with no terminal, such as `claude -p`, has no card. Claude Code asks its hooks
  there too, about a call that it would else refuse at once, and would wait for as long
  as the card does with nobody at a terminal to answer. The request says nothing of that,
  and the line of the call does.

  Then `TerminalRequests` holds a card and this process waits: for an app's answer, for
  the record to say that the call was decided in the terminal, for the script to be
  gone, or for its time to be up. The hook takes what an answer holds, not its yes or no
  alone: the replies to a question, and the rule that an allow of a call also saves
  (`FermixCoding.Claude.Approvals.terminal_decision/4`). A rule the owner allowed for good
  is kept with the folder's checks before Claude Code hears of it, as one allowed in a
  turn of Fermix's is, so what it then saves is no change that waits for a review
  (`ConfigReview.keep_rule/4`).

  What Claude Code is told is no proof that it took it, so after an app's answer too the
  record says what became of the call, and nothing else does. It says so at once of a call
  that can change something and of a plan, which have a line that they began. A question
  has none, and its result says at once that it was answered. Of a call that only reads
  the result comes once that is over: so the holder is told after ten seconds that nothing
  confirms the answer, and the record is read on for ten minutes. When this engine cannot
  say anything, the script gets no answer, and the terminal's own question is as it was.

  Any program of the owner's account can ask here in a real session's words and be
  given the owner's answer. Claude Code runs a call only on what its own script prints,
  and the owner is told that an answer was taken only once the record has it, so such a
  program gains no call. One thing does follow from it: a rule that the owner previewed
  and confirmed on such a card is kept with the open checks of its folder (`keep/2`)
  though Claude Code saved nothing, and so is one whose answer the terminal overtook. It
  is that exact rule, as the owner confirmed it, and only for the checks open at that
  moment.
  """
  @behaviour FermixCore.Coding.Executor.TerminalDoorRouter

  require Logger

  alias FermixCoding.Claude.Approvals
  alias FermixCoding.Claude.RecordCalls
  alias FermixCore.Coding.Executor.ClaudeRecord
  alias FermixCore.Coding.Executor.ClaudeTerminalPlugin
  alias FermixCore.Coding.Executor.ConfigReview
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.TerminalDoorRouter
  alias FermixCore.Coding.Executor.TerminalDoorTransport
  alias FermixCore.Coding.Executor.TerminalRequests
  alias FermixCore.Coding.Executor.Transcript
  alias FermixCore.Coding.Executor.Watcher
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Telemetry
  alias FermixCore.Harness.MachineStore

  @vendor "claude"
  # The most bytes of what a request names, over what any real one has: an ID of a
  # session has 36, one of a helper 17. A longer one is refused before it is looked up:
  # to follow the links in a path costs the square of its length.
  @longest_path 4_096
  @longest_tool 256
  @longest_id 128
  # Between two looks at the record while something is expected in it: for 2 s the
  # call's line, or what became of a call whose script is gone, and for 10 s what
  # Claude Code made of an app's answer.
  @look_ms 100
  @soon 20
  @confirming 100
  # Between two looks while a person is waited for, and where nothing confirmed an
  # app's answer in those 10 s: then for ten minutes more.
  @waiting_ms 1_000
  @running 600
  # A minute before Claude Code ends the script, so that this end is told as one.
  @limit_ms ClaudeTerminalPlugin.answer_s() * 1_000 - 60_000
  # The answers that let a call run, a question's among them: that is its result.
  @allowing [:allow_once, :allow_session, :save_rule, :submit]

  @impl TerminalDoorRouter
  def ask(request, opts) when is_map(request) and is_list(opts) do
    steps = [
      &shaped(&1, request),
      &known/1,
      &recorded/1,
      &shown/1,
      &watched/1,
      &paired/1,
      &held/1
    ]

    # What failed is told with what was known by then.
    asked =
      Enum.reduce_while(steps, {:ok, begun(opts)}, fn step, {:ok, run} ->
        case step.(run) do
          {:ok, run} -> {:cont, {:ok, run}}
          {:error, reason} -> {:halt, {:error, reason, run}}
        end
      end)

    case asked do
      {:ok, run} -> run |> timed() |> wait()
      {:error, reason, run} -> no_card(run, reason)
    end
  end

  @impl TerminalDoorRouter
  def refused(reason, opts) when is_atom(reason) and is_list(opts) do
    _nothing_to_tell = opts |> begun() |> no_card(reason)
    :ok
  end

  defp begun(opts) do
    now = Keyword.get(opts, :now, fn -> System.monotonic_time(:millisecond) end)

    run = %{
      request_id: Protocol.id(),
      since: now.(),
      now: now,
      schedule: Keyword.get(opts, :schedule, &Process.send_after(self(), &1, &2)),
      holder: Keyword.get(opts, :holder, TerminalRequests),
      hint: Keyword.get(opts, :hint, &hint/1),
      keep_rule: Keyword.get(opts, :keep_rule, &ConfigReview.keep_rule/4),
      opts: opts,
      task: nil,
      card: nil,
      watching: nil,
      look: nil,
      limit: nil
    }

    :ok = point(run, %{state: :asked})
    run
  end

  # --- from a request to its card ---------------------------------------------------

  # A helper's request says that it is one's, and was seen to: it has an `agent_id`,
  # beside the ID and the record of the main session. Its calls are in a record of its
  # own, so a card for it could be settled by nothing.
  defp shaped(
         run,
         %{
           "hook_event_name" => "PermissionRequest",
           "session_id" => native,
           "transcript_path" => named,
           "tool_name" => tool,
           "tool_input" => input
         } = request
       )
       when byte_size(native) in 1..@longest_id and byte_size(named) in 1..@longest_path and
              byte_size(tool) in 1..@longest_tool and is_map(input) do
    case request["agent_id"] do
      nil ->
        # A question and a plan come without what Claude Code suggests with other calls.
        suggested = request["permission_suggestions"]
        asked = %{native: native, named: named, tool: tool, input: input, suggested: suggested}
        {:ok, Map.merge(run, asked)}

      id when byte_size(id) in 1..@longest_id ->
        {:error, :subagent}

      _none_of_claude_codes ->
        {:error, :malformed}
    end
  end

  defp shaped(_run, _request), do: {:error, :malformed}

  defp known(run) do
    with {:ok, session} <- TerminalRequests.session(@vendor, run.native, run.opts),
         do: {:ok, Map.merge(run, %{session: session, task: session.task_id})}
  end

  defp recorded(run) do
    source = Transcript.source(run.opts)

    with {:ok, path} <- Transcript.resolve(run.session, run.opts),
         {:named, {:ok, ^path}} <- {:named, Watcher.check(source, run.named)} do
      {:ok, Map.put(run, :path, path)}
    else
      {:named, _another} -> {:error, :other_record}
      {:error, _reason} -> {:error, :record_unavailable}
    end
  end

  # What Claude Code suggested is in the replies from here on.
  defp shown(run) do
    {suggested, run} = Map.pop!(run, :suggested)
    home = Keyword.get_lazy(run.opts, :home, &System.user_home!/0)
    place = %{dir: run.session.cwd, home: home}

    with {:ok, event, replies} <-
           Approvals.terminal_card(run.tool, run.input, suggested, place),
         do: {:ok, Map.merge(run, %{event: event, replies: replies})}
  end

  defp watched(run) do
    case TerminalDoorTransport.watch() do
      :ok -> {:ok, run}
      {:error, _gone} -> {:error, :hung_up}
    end
  end

  defp paired(run) do
    with {:ok, rows, at} <- ClaudeRecord.newest(run.path),
         do: paired(Map.put(run, :at, at), rows, @soon)
  end

  # The one open call with the request's tool and input. One that was decided already
  # is another, asked for before: this request's own line is still to come. What a line
  # says of where its call was made stands, so there is nothing more to look for.
  defp paired(run, rows, left) do
    case call(run, rows) do
      {:ok, id} -> {:ok, Map.put(run, :call, id)}
      {:error, final} when final in [:several_calls, :no_terminal] -> {:error, final}
      {:error, reason} when left == 0 -> {:error, reason}
      {:error, _not_yet} -> look_further(run, rows, left)
    end
  end

  defp look_further(run, rows, left) do
    run = scheduled(run, @look_ms)

    with :look <- next(run), {:ok, more, at} <- ClaudeRecord.since(run.path, run.at) do
      paired(%{run | at: at}, rows ++ more, left - 1)
    else
      {:error, reason} -> {:error, reason}
      :gone -> {:error, :hung_up}
      :door_closed -> {:error, :door_closed}
    end
  end

  defp call(run, rows) do
    case RecordCalls.call_of(rows, run.tool, run.input) do
      {:ok, id} -> open(rows, id)
      :several -> {:error, :several_calls}
      :none -> {:error, :call_not_found}
    end
  end

  defp open(rows, id) do
    cond do
      said(rows, id) -> {:error, :already_decided}
      not RecordCalls.made_in_terminal?(rows, id) -> {:error, :no_terminal}
      true -> {:ok, id}
    end
  end

  defp said(rows, id), do: Enum.find_value(rows, &RecordCalls.said_of(&1, id))

  # The holder is watched before it is asked, so that its end is never missed.
  defp held(run) do
    with {:ok, turn} <- ClaudeRecord.turn(run.path, run.at, run.native),
         run = %{run | watching: Process.monitor(run.holder)},
         ask = Map.take(run, [:request_id, :session, :call, :event, :since]),
         {:ok, id} <- TerminalRequests.hold(run.holder, Map.put(ask, :native_turn, turn)),
         do: {:ok, %{run | card: id}}
  end

  # The log and the trace say why, since the owner sees nothing of such a request.
  defp no_card(run, reason) do
    :ok = point(run, %{state: :ended, outcome: :no_card, reason: reason})

    Logger.info(
      "A request for approval of a Claude Code terminal session got no card: #{inspect(reason)}"
    )

    if reason in [:hung_up, :door_closed, :holder_unavailable],
      do: :drop,
      else: {:reply, %{}, fn _how -> look_again(run, reason) end}
  end

  # The list may have yet to take the session in: it is told of the record the request
  # names, which it reads and judges itself, as any file that changed. The session's next
  # request can then have a card.
  defp look_again(run, :unknown_session) do
    case Watcher.check(Transcript.source(run.opts), run.named) do
      {:ok, path} -> run.hint.(path)
      :ignore -> :ok
    end
  end

  defp look_again(_run, _reason), do: :ok

  defp hint(path) do
    Enum.each(Index.watched(@vendor), &Index.hint(Index, &1, path))
  catch
    :exit, reason ->
      Logger.warning("Code could not be asked to look for a session: #{inspect(reason)}")
  end

  # --- while it waits ---------------------------------------------------------------

  defp timed(run) do
    token = make_ref()
    _timer = run.schedule.({:limit, token}, @limit_ms)
    scheduled(%{run | limit: token}, @waiting_ms)
  end

  # Ends at its limit at the latest.
  defp wait(run) do
    case next(run) do
      :look ->
        looked(run)

      {:answer, answer} ->
        answered(run, answer)

      :gone ->
        hung_up(run)

      :limit ->
        over(run, :limit)

      :door_closed ->
        :ok = ended(run, :door_closed, nil)
        :drop

      # The next holder ends the card.
      :holder_gone ->
        :drop
    end
  end

  defp looked(run) do
    case news(run) do
      {:nothing, run} -> run |> scheduled(@waiting_ms) |> wait()
      {:said, said} -> over(run, said)
      {:error, reason} -> over(run, reason)
    end
  end

  # Claude Code is told of an answer only while the record has none: what the person
  # decided in the terminal stands.
  defp answered(run, answer) do
    with {:nothing, run} <- news(run), {:ok, decision} <- decision(run, answer) do
      :ok = keep(run, answer)
      {:reply, decision, &given(run, answer.kind, &1)}
    else
      {:said, said} -> over(run, said)
      {:error, reason} -> over(run, reason)
    end
  end

  # The answer goes out whatever comes of this, which `ConfigReview` has logged. A rule for
  # the session is in no file, and its choice names none.
  defp keep(run, %{kind: :save_rule, choice: id}) do
    %{"rule" => %{"match" => match}} = Enum.find(run.event["choices"], &(&1["id"] == id))
    store = Keyword.get(run.opts, :store, MachineStore)
    _kept = run.keep_rule.(store, run.session, run.replies[id], match)
    :ok
  end

  defp keep(_run, _answer), do: :ok

  # The app that answered waits for the first looks alone.
  defp given(run, kind, :sent) do
    with {:nothing, run} <- looks(run, kind, {@look_ms, @confirming}, :unconfirmed) do
      :ok = TerminalRequests.unconfirmed(run.holder, run.card)
      settle(run, kind, {@waiting_ms, @running}, :unconfirmed)
    end
  end

  defp given(run, _kind, :unsent), do: settle(run, nil, {@look_ms, @soon}, :hung_up)

  defp over(run, how) do
    :ok = ended(run, how, nil)
    {:reply, %{}, fn _how -> :ok end}
  end

  # An answer in the hook's words. One that the card did not offer has none. The holder
  # hands over none of those, and were one to come, the terminal's own question stays.
  defp decision(run, %{kind: kind, choice: choice, answers: answers}) do
    case Approvals.terminal_decision(run.tool, run.input, run.replies[choice], answers) do
      {:ok, decision} ->
        said = %{"hookEventName" => "PermissionRequest", "decision" => decision}
        {:ok, %{"hookSpecificOutput" => said}}

      :invalid ->
        Logger.error(
          "An app's answer to a Claude Code terminal session has no words of its hook's, " <>
            "and was not given: #{kind}"
        )

        {:error, :answer_unusable}
    end
  end

  # Claude Code ends the script as the person answers in the terminal, and writes at
  # once what they said. A person who left the session is none who answered.
  defp hung_up(run) do
    _an_answer_that_came_goes_nowhere = TerminalRequests.closing(run.holder, run.card)
    :ok = settle(run, nil, {@look_ms, @soon}, :hung_up)
    :drop
  end

  # The card ends by what the record says of the call within `looks`, or `otherwise`. The
  # script is gone, so nobody waits for it but the card.
  defp settle(run, kind, looks, otherwise) do
    with {:nothing, run} <- looks(run, kind, looks, otherwise),
         do: ended(run, otherwise, kind)
  end

  # `:ok` once the card has ended, or its holder has. `{:nothing, run}` once `left` more
  # looks, `ms` apart, have found nothing. A door that closes leaves one look.
  defp looks(run, _kind, {_ms, 0}, _otherwise), do: {:nothing, run}

  defp looks(run, kind, {ms, left}, otherwise) do
    run = scheduled(run, ms)

    case look_or_end(run) do
      :look ->
        with {:nothing, run} <- settled(run, kind),
             do: looks(run, kind, {ms, left - 1}, otherwise)

      :door_closed ->
        with {:nothing, run} <- settled(run, kind), do: ended(run, otherwise, kind)

      :holder_gone ->
        :ok
    end
  end

  defp settled(run, kind) do
    case news(run) do
      {:nothing, run} -> {:nothing, run}
      {:said, said} -> ended(run, said, kind)
      {:error, reason} -> ended(run, reason, kind)
    end
  end

  # With nobody at the other end no answer, no limit and no hang-up counts any more.
  # Each comes once at most.
  defp look_or_end(run) do
    case next(run) do
      told when told in [:look, :door_closed, :holder_gone] -> told
      _too_late -> look_or_end(run)
    end
  end

  # What the record has of the call since the last look. A second open call that asks
  # the same leaves the card without one of its own.
  defp news(run) do
    with {:ok, rows, at} <- ClaudeRecord.since(run.path, run.at) do
      cond do
        said = said(rows, run.call) -> {:said, said}
        another?(run, rows) -> {:error, :several_calls}
        true -> {:nothing, %{run | at: at}}
      end
    end
  end

  defp another?(run, rows) do
    case RecordCalls.call_of(rows, run.tool, run.input) do
      {:ok, id} -> id != run.call
      :several -> true
      :none -> false
    end
  end

  # --- how it ends ------------------------------------------------------------------

  # `kind` is what Claude Code was told, nil when it was told nothing. An app gave
  # the answer only where the record says the same: that the call began, which does not
  # say on whose word, or that a hook let it run or refused it. A hook that said another
  # thing than this one did is another of the owner's. A call that was stopped as it ran
  # had begun.
  defp ended(run, how, kind),
    do: TerminalRequests.ended(run.holder, run.card, ending(how, kind))

  defp ending(how, kind) when how in [:started, :stopped_during_run, {:allowed, :hook}],
    do: decided(:allowed, kind in @allowing)

  defp ending({:allowed, :another}, _kind), do: decided(:allowed, false)
  defp ending(:denied, kind), do: decided(:denied, kind == :deny)

  defp ending(how, _kind) when how in [:declined, :refused, :stopped_before_run],
    do: decided(:denied, false)

  # A result that says neither.
  defp ending(:ended, kind), do: unanswered(:call_over, kind)
  defp ending(reason, kind) when is_atom(reason), do: unanswered(reason, kind)

  defp decided(outcome, by_app?),
    do: %{outcome: outcome, by: if(by_app?, do: :app, else: :terminal), reason: nil}

  defp unanswered(reason, kind),
    do: %{outcome: :unanswered, by: nil, reason: reason, given: kind}

  # --- what this process is told ----------------------------------------------------

  defp scheduled(run, ms) do
    token = make_ref()
    _timer = run.schedule.({:look, token}, ms)
    %{run | look: token}
  end

  # The next message that says something. A tick or an answer of an earlier wait says
  # nothing, nor does what the server sends itself.
  defp next(%{look: look, limit: limit, card: card, watching: watching} = run) do
    receive do
      {:look, ^look} -> :look
      {:limit, ^limit} -> :limit
      {:terminal_request, ^card, {:answer, answer}} -> {:answer, answer}
      {:DOWN, ^watching, :process, _holder, _reason} -> :holder_gone
      {:EXIT, _from, reason} when reason != :normal -> :door_closed
      other -> if TerminalDoorTransport.gone?(other), do: :gone, else: next(run)
    end
  end

  defp point(run, more) do
    ids = %{request_id: run.request_id, vendor: @vendor, waited_ms: run.now.() - run.since}
    task = if run.task, do: %{task_id: run.task}, else: %{}
    Telemetry.terminal_request(ids |> Map.merge(task) |> Map.merge(more))
  end
end
