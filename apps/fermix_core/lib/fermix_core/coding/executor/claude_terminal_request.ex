defmodule FermixCore.Coding.Executor.ClaudeTerminalRequest do
  @moduledoc """
  A Claude Code session in the owner's terminal asks for an approval: what its
  plugin's script sends to the terminal door, from the question to what became of it
  (`TerminalDoorRouter`). It runs in the connection's own process.

  The session is the one Fermix has under the ID the request names, and its record the
  file Fermix has for that session, never one a request names: a request that names
  another is refused. Where Fermix has not listed the session yet, the list is told which
  file the request names, and judges that for itself.

  A run with no terminal, such as `claude -p`, has no card. Claude Code asks its hooks
  there too, about a call that it would else refuse at once, and would wait for as long
  as the card does with nobody at a terminal to answer. The request says nothing of that,
  but it names the turn, and the lines of the turn in the record say where it runs. So a
  card needs the `prompt_id` that the hook is given, and a `promptId` and an `entrypoint`
  in the turn's `user` lines, as Claude Code 2.1.358 was seen to have them. One without
  them gets no card, and the log says which it lacks: `:turn_unnamed` for the first,
  `:turn_not_found` for the second and `:no_terminal` for the third.

  A request names no call, and the card stands without one: Claude Code mostly writes the
  message that makes the call only once its question is answered. So which call it is, and
  what became of it, are both read from what the record has once the card stands
  (`RecordCalls`), and the call that an app's answer denied is known as the card ends.
  Of two commands with the same words in one message Claude Code asks for the second as
  soon as the first is answered, and what the record says next is of the first. So the
  second waits for the first one's card to end, for a second at most, and else has none.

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

  Any program of the owner's account can ask here in a real session's words and be given
  the owner's answer. It has to know a session that Fermix lists and the `prompt_id` of one
  of its turns in a terminal, both of which that account can read, and then gets a card for
  any tool and input: no call that asks the same has to be open. A question is among them,
  so what the owner types in reply to one goes to that program too. Fermix trusts the
  account's own programs with that much. Claude Code runs a call only on what its own script
  prints, and the owner is told that an answer was taken only once the record has it, so
  such a program gains no call. One thing more follows: a rule that the owner previewed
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
  alias FermixCore.Coding.Executor.ClaudeTranscript
  alias FermixCore.Coding.Executor.ConfigReview
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.TerminalDoorRouter
  alias FermixCore.Coding.Executor.TerminalDoorTransport
  alias FermixCore.Coding.Executor.TerminalRequests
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
  # Between two looks at the record while something is expected in it: for 2 s what
  # became of a call whose script is gone, and for 10 s what Claude Code made of an app's
  # answer. For 1 s a request waits so for the card of another that asks the same.
  @look_ms 100
  @soon 20
  @confirming 100
  @tries 10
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
      &turned/1,
      &single/1,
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
      {:ok, run} -> carded(run)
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
  # own, so a card for it could be settled by nothing. One that names no turn is judged
  # with the others whose turn is not found.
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
    case {request["agent_id"], request["prompt_id"]} do
      {nil, prompt} when is_nil(prompt) or byte_size(prompt) in 1..@longest_id ->
        # A question and a plan come without what Claude Code suggests with other calls.
        suggested = request["permission_suggestions"]
        asked = %{native: native, named: named, prompt: prompt, suggested: suggested}
        {:ok, run |> Map.merge(asked) |> Map.merge(%{tool: tool, input: input})}

      {id, _prompt} when byte_size(id) in 1..@longest_id ->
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
    source = ClaudeTranscript.source(run.opts)

    with {:ok, path} <- ClaudeTranscript.resolve(run.session, run.opts),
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

  # The prompt that opened the turn is in the record before the request comes, so one look
  # says it. The newest line of the turn is the one that counts.
  defp turned(%{prompt: nil}), do: {:error, :turn_unnamed}

  defp turned(%{prompt: prompt} = run) do
    with {:ok, run} <- looked_at(run),
         {:ok, :terminal} <-
           ClaudeRecord.latest(run.path, run.at, prompt, &RecordCalls.ran_in(&1, prompt)) do
      {:ok, run}
    else
      {:ok, :elsewhere} -> {:error, :no_terminal}
      {:ok, nil} -> {:error, :turn_not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  # A line of the call can be there all the same, where another hook of the owner's runs
  # before each call. Of two that it can be, nothing would tell which one it is.
  defp single(run) do
    if RecordCalls.found(run.calls) == :several,
      do: {:error, :several_calls},
      else: {:ok, run}
  end

  # The record as it stands, and the calls in it that the request can be for.
  defp looked_at(run) do
    with {:ok, rows, at} <- ClaudeRecord.newest(run.path) do
      calls = RecordCalls.asked(rows, run.prompt, run.tool, run.input)
      {:ok, Map.merge(run, %{at: at, calls: calls})}
    end
  end

  # The holder is watched before it is asked, so that its end is never missed.
  defp held(run) do
    with {:ok, turn} <- ClaudeRecord.turn(run.path, run.at, run.native) do
      ask = Map.take(run, [:request_id, :session, :tool, :input, :event, :since])
      run = %{run | watching: Process.monitor(run.holder)}
      hold(run, Map.put(ask, :native_turn, turn), @tries)
    end
  end

  defp hold(run, ask, left) do
    case TerminalRequests.hold(run.holder, ask) do
      {:ok, id} -> {:ok, %{run | card: id}}
      {:error, :already_asked} when left > 0 -> run |> scheduled(@look_ms) |> again(ask, left - 1)
      {:error, reason} -> {:error, reason}
    end
  end

  # Another request of the same words has a card, which can end at any time now.
  defp again(run, ask, left) do
    case next(run) do
      :look -> hold(run, ask, left)
      :gone -> {:error, :hung_up}
      :door_closed -> {:error, :door_closed}
      :holder_gone -> {:error, :holder_unavailable}
    end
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
    case Watcher.check(ClaudeTranscript.source(run.opts), run.named) do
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

  # What settles the card is what the record says from here on. While the request waited for
  # it, another of the same words can have been decided, and that call is not this one's.
  defp carded(run) do
    with {:ok, run} <- looked_at(run), {:nothing, run} <- told(run) do
      run |> timed() |> wait()
    else
      {:over, how, run} -> over(run, how)
      {:error, reason} -> over(run, reason)
    end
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
      {:over, how, run} -> over(run, how)
    end
  end

  # Claude Code is told of an answer only while the record has none: what the person
  # decided in the terminal stands.
  defp answered(run, answer) do
    with {:nothing, run} <- news(run), {:ok, decision} <- decision(run, answer) do
      :ok = keep(run, answer)
      {:reply, decision, &given(run, answer.kind, &1)}
    else
      {:over, how, run} -> over(run, how)
      {:error, reason} -> over(run, reason)
    end
  end

  # The answer goes out whatever comes of this, which `ConfigReview` has logged. A rule for
  # the session is in no file, and its choice names none.
  defp keep(run, %{kind: :save_rule, choice: id}) do
    %{"rule" => %{"match" => match}} = Enum.find(run.event["choices"], &(&1["id"] == id))
    store = Keyword.get(run.opts, :store, MachineStore)
    _kept = run.keep_rule.(store, Map.put(run.session, :agent, @vendor), run.replies[id], match)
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
      {:over, how, run} -> ended(run, how, kind)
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

  # What the record has of the call since the last look. A second call that asks the same
  # leaves the card without one of its own.
  defp news(run) do
    case ClaudeRecord.since(run.path, run.at) do
      {:ok, rows, at} -> told(%{run | at: at, calls: RecordCalls.read(run.calls, rows)})
      {:error, reason} -> {:over, reason, run}
    end
  end

  defp told(run) do
    case RecordCalls.found(run.calls) do
      {:ok, _id, said} when said != nil -> {:over, said, run}
      :several -> {:over, :several_calls, run}
      _nothing_yet -> {:nothing, run}
    end
  end

  # --- how it ends ------------------------------------------------------------------

  # `kind` is what Claude Code was told, nil when it was told nothing. The call goes with
  # the ending where the record named it: history says of that one who refused it.
  defp ended(run, how, kind) do
    ending = Map.put(ending(how, kind), :call, call(run))
    TerminalRequests.ended(run.holder, run.card, ending)
  end

  defp call(run) do
    case RecordCalls.found(run.calls) do
      {:ok, id, _said} -> id
      _none_or_several -> nil
    end
  end

  # An app gave the answer only where the record says the same: that the call began, which
  # does not say on whose word, or that a hook let it run or refused it. A hook that said
  # another thing than this one did is another of the owner's. A call that was stopped as
  # it ran had begun.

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
