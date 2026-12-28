defmodule FermixCore.Coding.Executor.TerminalRequests do
  @moduledoc """
  The requests for approval that wait in sessions the owner runs in a terminal.
  The terminal asks its own question all the while, and this is where the owner's
  apps can answer it instead.

  A request belongs to the process that holds its connection, the asker. That
  process knows the harness and its words: it finds the call a request is for, hands
  it over here as a card, gives an answer back in the harness's words and reads in
  the session's own record what came of it. Nothing here names a harness.

  What is held is only in this process's memory, and an asker watches it. So when
  one of the two goes, the other lets go: an asker that ends leaves its card
  unanswered, and when this process ends every asker answers its harness nothing.
  The store has a row for each card, for the revision and the home's notices
  (`Store.TerminalRequests`). A start ends the rows an earlier process left, since
  no answer can reach their askers any more.

  A card ends once: `:allowed` or `:denied`, by an app or by the terminal, or
  `:unanswered`. `:terminal` means that no Fermix app gave the answer that counted.
  An app that answers hears nothing until then (`answer/4`): an answer on its way to
  a harness is not yet one the harness took. Where its asker finds that nothing says so
  yet (`unconfirmed/2`), the app hears that nobody knows, and the card waits on for its
  ending: a call that only reads can run for minutes with no word of it.

  All cards that wait in one session are under one turn, until the last has ended.
  """
  use GenServer
  require Logger

  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Decision
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Telemetry
  alias FermixCore.Harness.MachineStore

  # A turn asks for a few calls at once, and a person answers one at a time. The
  # door has room for 64 connections (`TerminalDoor`), half of which can wait here.
  @most_of_a_session 8
  @most 32
  @retry_ms 60_000
  @retries 30
  # Over the 10 s after which an asker says that nothing confirms an answer.
  @answer_ms 15_000
  @view_ms 5_000
  @choices ~w(allow_once deny)
  # What of a session a card needs until it has ended, each a string.
  @of_session ~w(home owner executor_id task_id thread_id vendor native_id)a

  @typedoc """
  A request as its asker hands it over. `event` is a card in the words of a driver's
  own question, `call` is the harness's ID of the call, `native_turn` the turn the
  session's record is in, and `since` when the request came, in monotonic ms.
  """
  @type ask :: %{
          request_id: String.t(),
          session: map(),
          call: String.t(),
          native_turn: String.t() | nil,
          event: map(),
          since: integer()
        }

  @typedoc "What came of a card. `reason` is why nobody's answer counted."
  @type ending :: %{
          outcome: :allowed | :denied | :unanswered,
          by: :app | :terminal | nil,
          reason: atom()
        }

  @typedoc """
  The cards of a session, as an app shows them: those that wait for an answer, and
  apart from them those that were answered and that nothing confirms yet. A card is what
  an app shows of a turn's own (`Decision`), with `opened_at`. One that is answered has
  beside that the `choice` that was sent, the `actor` whose it was, and `answered_at`.
  Both times are in seconds.
  """
  @type view :: %{turn_id: String.t() | nil, cards: [map()], unconfirmed: [map()]}

  @doc """
  Options: `:name`, `:store`, `:registry`, `:now` (monotonic ms), `:clock` (the time of
  day in seconds) and `:schedule` (`(message, ms) -> term`).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc """
  The session whose own ID is `native`, as Fermix knows it, when a request of it may
  have a card: Code is on, and the session is listed, approved, not archived, and
  not in a turn that Fermix runs. Asked in the caller, not in the holder.
  """
  @spec session(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def session(vendor, native, opts \\ [])
      when is_binary(vendor) and is_binary(native) and is_list(opts) do
    if Protocol.available?(opts),
      do: stored(Keyword.get(opts, :store, MachineStore), {:session, vendor, native}),
      else: {:error, :coding_off}
  end

  @doc """
  Holds `ask` for the calling process, which is its asker from here on, and gives
  the ID of its card. The asker then gets `{:terminal_request, id, {:answer, choice}}`
  at most once, `choice` being `:allow_once` or `:deny`, and says how the card ended
  (`ended/3`).

  Raises for an ask that is not whole: here and not in the holder, which has the cards
  of other sessions too. What it raises says nothing of what is asked.
  """
  @spec hold(GenServer.server(), ask()) :: {:ok, String.t()} | {:error, term()}
  def hold(server, ask) when is_map(ask) do
    unless whole?(ask), do: raise(ArgumentError, "a request for approval that is not whole")
    GenServer.call(server, {:hold, ask}, :infinity)
  catch
    :exit, _reason -> {:error, :holder_unavailable}
  end

  defp whole?(%{request_id: id, call: call, since: since, native_turn: turn} = ask)
       when is_binary(id) and is_binary(call) and is_integer(since) and
              (is_binary(turn) or is_nil(turn)) do
    match?(%{session: %{}, event: %{}}, ask) and
      Enum.all?(@of_session, &is_binary(ask.session[&1])) and
      match?({:ok, _}, Jason.encode(ask.event))
  end

  defp whole?(_ask), do: false

  @doc """
  The cards of session `task`, and the turn they are under: nil when it has none. Each
  of the two lists is in the order its cards were asked, the oldest first. No two share a
  place in it, though two can share an `opened_at`: so those that stay come in the same
  order at every read. One whose answer is on its way still is in neither list, and keeps
  the turn.
  """
  @spec open(GenServer.server(), map(), String.t()) ::
          {:ok, view()} | {:error, :holder_unavailable}
  def open(server, %{home: _, owner: _} = scope, task) when is_binary(task) do
    GenServer.call(server, {:open, place(scope, task)}, @view_ms)
  catch
    :exit, _reason -> {:error, :holder_unavailable}
  end

  @doc """
  An app's answer: `coding_answer`'s fields, of which the session's revision is not
  read, as it moves with every other card of the session. It comes back once the
  card has ended, or once nothing says for 10 s that the answer was taken, which is
  `:outcome_unknown`. The card can end by that answer all the same, later: `open/3` has
  it until then, and `listen/2` tells its ending. `:already_resolved` is an answer that
  lost to the terminal, or to another app's, or that came once the card had ended.
  """
  @spec answer(GenServer.server(), map(), String.t(), map()) ::
          {:ok, %{accepted: true}} | {:error, term()}
  def answer(
        server,
        %{home: _, owner: _} = scope,
        actor,
        %{"task_id" => task, "turn_id" => _, "decision_id" => id, "request_id" => request} = req
      )
      when is_binary(actor) and is_binary(task) and is_binary(id) and is_binary(request) do
    GenServer.call(server, {:answer, place(scope, task), actor, req}, @answer_ms)
  catch
    :exit, {why, {GenServer, :call, _}} when why in [:noproc, :normal] -> unheld(:inactive)
    :exit, _reason -> unheld(:outcome_unknown)
  end

  # Refuses an answer to a card that nobody holds, so that there is no request to name.
  defp unheld(reason) do
    :ok =
      Telemetry.terminal_request(%{
        request_id: nil,
        vendor: nil,
        state: :answer_refused,
        reason: reason,
        waited_ms: 0
      })

    {:error, reason}
  end

  @doc """
  The harness let go of the asker's connection, so no answer can reach it any more:
  none is taken from here on. `:answered` when one was already.
  """
  @spec closing(GenServer.server(), String.t()) :: :open | :answered | :gone
  def closing(server, id) when is_binary(id) do
    GenServer.call(server, {:closing, id}, :infinity)
  catch
    :exit, _reason -> :gone
  end

  @doc """
  An app's answer to card `id` went to the harness, and nothing says yet that it was
  taken. The app hears that, and the card waits for its ending apart from the open ones.
  """
  @spec unconfirmed(GenServer.server(), String.t()) :: :ok
  def unconfirmed(server, id) when is_binary(id) do
    GenServer.call(server, {:unconfirmed, id}, :infinity)
  catch
    # An app that waited was told as the holder went.
    :exit, _reason -> :ok
  end

  @doc "What came of card `id`. Only the first word on a card counts."
  @spec ended(GenServer.server(), String.t(), ending()) :: :ok
  def ended(server, id, %{outcome: outcome, by: by, reason: reason} = ending)
      when is_binary(id) and is_atom(reason) and
             ((outcome in [:allowed, :denied] and by in [:app, :terminal]) or
                (outcome == :unanswered and is_nil(by))) do
    GenServer.call(server, {:ended, id, ending}, :infinity)
  catch
    # The holder that comes next ends every card this one held.
    :exit, _reason -> :ok
  end

  @doc """
  Sends the calling process `{:coding_terminal_request, told}` as a card of the
  owner's opens and as one ends, each once: `state` (`:open` or `:ended`), its
  `decision_id`, `task_id`, `turn_id` and `executor_id`, `waiting`, whether a card of
  the session still waits, and for an ending its `outcome` and `by`.
  """
  @spec listen(map(), keyword()) :: :ok
  def listen(%{home: _, owner: _} = scope, opts \\ []) when is_list(opts) do
    registry = Keyword.get(opts, :registry, FermixCore.Coding.Registry)
    {:ok, _} = Registry.register(registry, key(scope), nil)
    :ok
  end

  defp key(scope), do: {:terminal_requests, scope.home, scope.owner}
  defp place(scope, task), do: {scope.home, scope.owner, task}

  @impl true
  def init(opts) do
    # It holds what the owner's sessions want to run.
    Process.flag(:sensitive, true)

    state = %{
      store: Keyword.get(opts, :store, MachineStore),
      registry: Keyword.get(opts, :registry, FermixCore.Coding.Registry),
      now: Keyword.get(opts, :now, fn -> System.monotonic_time(:millisecond) end),
      clock: Keyword.get(opts, :clock, fn -> System.os_time(:second) end),
      schedule: Keyword.get(opts, :schedule, &Process.send_after(self(), &1, &2)),
      cards: %{},
      # The ends that were told and could not be written, by the ID of their card.
      unwritten: %{},
      sweep: nil,
      left: @retries
    }

    {:ok, state, {:continue, :sweep}}
  end

  @impl true
  def handle_continue(:sweep, s), do: {:noreply, sweep(s)}

  @impl true
  def handle_call({:hold, ask}, {asker, _}, s) do
    case taken(s, ask) do
      {:ok, held} ->
        held = Map.put(held, :ref, Process.monitor(asker))
        s = put_in(s.cards[held.card.id], Map.put(held, :asker, asker))
        :ok = point(s, held, %{state: :held})
        :ok = tell(s, held, %{state: :open})
        {:reply, {:ok, held.card.id}, s}

      {:error, reason} ->
        {:reply, {:error, reason}, unsure(s, reason)}
    end
  end

  def handle_call({:open, place}, _from, s) do
    held = s |> of_session(place) |> Enum.sort_by(& &1.card.asked)
    cards = for %{stands: :open} = one <- held, do: shown(one)
    unconfirmed = for %{stands: :unconfirmed} = one <- held, do: shown(one)
    {:reply, {:ok, %{turn_id: turn_of(held), cards: cards, unconfirmed: unconfirmed}}, s}
  end

  def handle_call({:answer, place, actor, req}, from, s) do
    held = Enum.find(of_session(s, place), &(&1.card.id == req["decision_id"]))

    case answered(s, held, place, actor, req) do
      {:ok, choice} ->
        send(held.asker, {:terminal_request, held.card.id, {:answer, choice}})
        answer = %{choice: choice, actor: actor, answered_at: s.clock.()}
        held = %{held | stands: :answered, from: from, answer: answer}
        {:noreply, put_in(s.cards[held.card.id], held)}

      {:error, reason} ->
        :ok = logged(reason)
        {:reply, refused(s, held, reason), s}
    end
  end

  def handle_call({:closing, id}, _from, s) do
    case s.cards[id] do
      nil -> {:reply, :gone, s}
      %{answer: %{}} -> {:reply, :answered, s}
      held -> {:reply, :open, put_in(s.cards[id], %{held | stands: :closing})}
    end
  end

  # Said once, while the app that answered waits.
  def handle_call({:unconfirmed, id}, _from, s) do
    case s.cards[id] do
      %{stands: :answered} = held ->
        :ok = point(s, held, %{state: :answer_unconfirmed})
        GenServer.reply(held.from, {:error, :outcome_unknown})
        {:reply, :ok, put_in(s.cards[id], %{held | stands: :unconfirmed, from: nil})}

      _none_that_waits ->
        {:reply, :ok, s}
    end
  end

  def handle_call({:ended, id, ending}, _from, s) do
    case s.cards[id] do
      nil -> {:reply, :ok, s}
      held -> {:reply, :ok, finish(s, held, ending)}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, s) do
    case Enum.find(s.cards, fn {_id, held} -> held.ref == ref end) do
      nil -> {:noreply, s}
      {_id, held} -> {:noreply, finish(s, held, unanswered(:asker_lost))}
    end
  end

  def handle_info({:sweep, token}, %{sweep: token} = s) when is_reference(token),
    do: {:noreply, sweep(%{s | sweep: nil})}

  def handle_info(_stale, s), do: {:noreply, s}

  # A crash report and `:sys.get_status/1` show how the cards stand, never what one
  # asks, whose it is or who answered it. The last message can carry one too.
  @impl true
  def format_status(status) do
    status
    |> Map.replace(:message, :redacted)
    |> Map.replace_lazy(:state, &printable/1)
  end

  defp printable(s) do
    cards = Map.new(s.cards, fn {id, held} -> {id, held.stands} end)
    %{s | cards: cards, unwritten: Map.keys(s.unwritten)}
  end

  # --- a card opens -----------------------------------------------------------------

  defp taken(s, %{session: session} = ask) do
    others = of_session(s, place(session, session.task_id))

    with :ok <- room(s, others, ask),
         :ok <- answerable(ask.event),
         {:ok, turn} <- turn(s, others, ask),
         {:ok, card} <- card(ask, turn),
         {:ok, at} <- stored(s.store, {:ask, session, row(card, ask)}) do
      waits = %{card: card, opened_at: at, stands: :open, answer: nil, from: nil}
      {:ok, Map.merge(asked(ask), waits)}
    end
  end

  defp asked(ask), do: Map.take(ask, [:request_id, :session, :call, :since])

  defp room(s, others, ask) do
    cond do
      Enum.any?(others, &(&1.call == ask.call)) -> {:error, :already_asked}
      length(others) >= @most_of_a_session -> {:error, :session_full}
      map_size(s.cards) >= @most -> {:error, :full}
      true -> :ok
    end
  end

  # An asker can hand back two words, and no more is offered.
  defp answerable(%{"choices" => [_ | _] = choices} = event) do
    if Enum.all?(choices, &match?(%{"kind" => kind} when kind in @choices, &1)) and
         Map.get(event, "fields", []) == [],
       do: :ok,
       else: {:error, :unsupported_card}
  end

  defp answerable(_event), do: {:error, :unsupported_card}

  defp turn(s, [], %{native_turn: native} = ask) when is_binary(native),
    do: stored(s.store, {:turn, ask.session, native})

  defp turn(_s, [], _ask), do: {:error, :no_turn}
  defp turn(_s, others, _ask), do: {:ok, turn_of(others)}

  defp turn_of([]), do: nil
  defp turn_of([held | _]), do: held.card.view.turn_id

  # The digest is of this request alone: the same command asked for again has
  # another, so an answer to the one is none to the other.
  defp card(ask, turn) do
    place = %{thread_id: ask.session.thread_id, turn_id: turn, task_id: ask.session.task_id}

    case Decision.issue(Map.put(ask.event, "ref", ask.request_id), place, ask.request_id) do
      {:ok, %{view: %{blocked_reason: _}}} -> {:error, :too_long_to_show}
      {:ok, card} -> {:ok, card}
      {:error, _reason} -> {:error, :unsupported_card}
    end
  end

  defp row(card, ask) do
    %{
      decision_id: card.id,
      turn_id: card.view.turn_id,
      digest: card.digest,
      request_id: ask.request_id
    }
  end

  defp shown(held),
    do: held.card.view |> Map.put(:opened_at, held.opened_at) |> Map.merge(held.answer || %{})

  defp of_session(s, place) do
    for {_id, held} <- s.cards, place(held.session, held.session.task_id) == place, do: held
  end

  # --- an app's answer --------------------------------------------------------------

  defp answered(s, nil, place, _actor, req) do
    case stored(s.store, {:asked, place, req["decision_id"]}) do
      {:ok, true} -> {:error, :already_resolved}
      {:ok, false} -> {:error, :inactive}
      {:error, reason} -> {:error, reason}
    end
  end

  defp answered(_s, %{stands: stands}, _place, _actor, _req) when stands != :open,
    do: {:error, :already_resolved}

  defp answered(s, held, _place, actor, req) do
    with :ok <- same_turn(held, req["turn_id"]),
         {:ok, _response} <- Decision.answer(held.card, req, actor),
         row = row(held.card, held),
         {:ok, :claimed} <-
           stored(s.store, {:claim, held.session, row, actor, req["request_id"]}) do
      {:ok, choice(held.card.choices[req["choice_id"]])}
    end
  end

  defp same_turn(held, turn),
    do: if(held.card.view.turn_id == turn, do: :ok, else: {:error, :wrong_turn})

  defp choice(%{"kind" => "allow_once"}), do: :allow_once
  defp choice(%{"kind" => "deny"}), do: :deny

  defp refused(_s, nil, reason), do: unheld(reason)

  defp refused(s, held, reason) do
    :ok = point(s, held, %{state: :answer_refused, reason: reason})
    {:error, reason}
  end

  # A point has a word of Fermix's own. What the store says of a fault is only here.
  defp logged(reason) when is_atom(reason), do: :ok

  defp logged(reason) do
    Logger.error("An app's answer to a request for approval was not taken: #{inspect(reason)}")
  end

  # --- a card ends ------------------------------------------------------------------

  # Written before it is told, since who hears it reads the session's row.
  defp finish(s, held, ending) do
    Process.demonitor(held.ref, [:flush])
    s = %{s | cards: Map.delete(s.cards, held.card.id)}
    s = written(s, held, if(ending.outcome == :unanswered, do: "expired", else: "resolved"))
    if held.from, do: GenServer.reply(held.from, told(ending))
    :ok = point(s, held, Map.put(ending, :state, :ended))
    :ok = tell(s, held, Map.merge(%{state: :ended}, Map.take(ending, [:outcome, :by])))
    s
  end

  # Kept, where the store cannot take it, with no more than the store reads of it.
  defp written(s, held, state) do
    card = %{decision_id: held.card.id, turn_id: held.card.view.turn_id}
    the_end = {:end, Map.take(held.session, [:home, :task_id]), card, state}

    case stored(s.store, the_end) do
      {:ok, _ended_or_gone} -> s
      {:error, reason} -> due(put_in(s.unwritten[held.card.id], the_end), reason)
    end
  end

  defp told(%{by: :app}), do: {:ok, %{accepted: true}}
  defp told(%{by: :terminal}), do: {:error, :already_resolved}
  defp told(%{outcome: :unanswered}), do: {:error, :outcome_unknown}

  defp unanswered(reason), do: %{outcome: :unanswered, by: nil, reason: reason}

  # --- what nobody holds any more ---------------------------------------------------

  # The ends this holder told are written as they were told, and only then is a card
  # that nobody holds one whose asker is lost.
  defp sweep(s) do
    with :ok <- as_told(s.store, Map.values(s.unwritten)),
         {:ok, lost} <- stored(s.store, {:expire, Map.keys(s.cards)}) do
      Enum.each(lost, &lost(s, &1))
      settled(s)
    else
      # There is no store here, and so nothing in it.
      {:error, :no_coding_agent} -> settled(s)
      {:error, reason} -> due(s, reason)
    end
  end

  # One that was written before is written no more.
  defp as_told(_store, []), do: :ok

  defp as_told(store, [the_end | ends]) do
    with {:ok, _ended_or_gone} <- stored(store, the_end), do: as_told(store, ends)
  end

  defp settled(s), do: %{s | left: @retries, unwritten: %{}}

  defp lost(s, row) do
    ending = Map.put(unanswered(:lost), :state, :ended)
    ids = Map.take(row, [:request_id, :vendor, :task_id, :decision_id])
    waited = %{waited_ms: row.waited_s * 1_000}
    :ok = Telemetry.terminal_request(ending |> Map.merge(ids) |> Map.merge(waited))
    signal(s, row, Map.merge(%{state: :ended}, Map.take(ending, [:outcome, :by])))
  end

  # A write that got no answer may have been made: its card is held by nobody.
  defp unsure(s, {:store_unavailable, _} = reason), do: due(s, reason)
  defp unsure(s, _reason), do: s

  # Logged as it starts and as it is given up, not at each try between.
  defp due(%{sweep: token} = s, _reason) when is_reference(token), do: s

  defp due(%{left: 0} = s, reason) do
    Logger.error(
      "Fermix gave up ending requests for approval that no terminal waits with any more " <>
        "(#{inspect(reason)}): the store has them as open until Fermix starts again"
    )

    %{s | left: @retries}
  end

  defp due(s, reason) do
    if s.left == @retries do
      Logger.error(
        "Requests for approval that no terminal waits with any more could not be ended " <>
          "(#{inspect(reason)}); trying again every minute"
      )
    end

    token = make_ref()
    _timer = s.schedule.({:sweep, token}, @retry_ms)
    %{s | sweep: token, left: s.left - 1}
  end

  # --- told -------------------------------------------------------------------------

  defp point(s, held, more) do
    ids = %{
      request_id: held.request_id,
      vendor: held.session.vendor,
      task_id: held.session.task_id,
      decision_id: held.card.id,
      waited_ms: max(0, s.now.() - held.since)
    }

    Telemetry.terminal_request(Map.merge(ids, more))
  end

  defp tell(s, held, more) do
    ids = %{turn_id: held.card.view.turn_id, decision_id: held.card.id}
    signal(s, Map.merge(held.session, ids), more)
  end

  defp signal(s, row, more) do
    ids = Map.take(row, [:executor_id, :task_id, :turn_id, :decision_id])
    others = of_session(s, place(row, row.task_id))
    waiting = %{waiting: Enum.any?(others, &(&1.stands == :open))}
    told = ids |> Map.merge(waiting) |> Map.merge(more)
    Activity.signal([registry: s.registry], key(row), {:coding_terminal_request, told})
  end

  defp stored(store, op), do: MachineStore.operation({:turn, {:terminal, op}}, server: store)
end
