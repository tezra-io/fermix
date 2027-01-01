defmodule FermixCore.Coding.Executor.TerminalRequests do
  @moduledoc """
  The requests for approval that wait in sessions the owner runs in a terminal.
  The terminal asks its own question all the while, and this is where the owner's
  apps can answer it instead.

  A request belongs to the process that holds its connection, the asker. That
  process knows the harness and its words: it hands the request over here as a card,
  gives an answer back in the harness's words and reads in the session's own record
  which call it was for and what came of it. Nothing here names a harness.

  What is held is only in this process's memory, and an asker watches it. So when
  one of the two goes, the other lets go: an asker that ends leaves its card
  unanswered, and when this process ends every asker answers its harness nothing.
  The store has a row for each card, for the session's row in the list, its revision
  and the home's notices (`Store.TerminalRequests`), so each change of a card is
  written, then told (`listen/2`), and the home is asked to read what is there for it.
  A start ends the rows an earlier process left, since no answer can reach their askers
  any more.

  A card ends once: `:allowed` or `:denied`, by an app or by the terminal, or
  `:unanswered`. `:terminal` means that no app of this home gave the answer that counted:
  it came in the terminal, or in an app of another Fermix home on the computer.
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
  alias FermixCore.Coding.Home.Follow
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
  # What an app can choose of a card. To stop is none of them, since the turn is not one
  # of Fermix's.
  @choices ~w(allow_once allow_session save_rule submit deny)
  @kinds Map.new(@choices, &{&1, String.to_atom(&1)})
  # What a harness was given of an answer, nil where it was given none.
  @given [nil | Map.values(@kinds)]
  # One whose terminal has just decided it takes no answer any more, and waits for its
  # ending a moment longer. The store has both as waiting, and so does the row.
  @waits [:open, :closing]
  # What of a session a card needs until it has ended, each a string.
  @of_session ~w(home owner executor_id task_id thread_id vendor native_id)a

  @typedoc """
  A request as its asker hands it over. `event` is a card in the words of a driver's
  own question, and names no step of the session: the harness can have written none yet.
  `tool` and `input` are what the harness asked about, and tell one request of a session
  from another. `native_turn` is the turn the session's record is in, and `since` when
  the request came, in monotonic ms.
  """
  @type ask :: %{
          request_id: String.t(),
          session: map(),
          tool: String.t(),
          input: map(),
          native_turn: String.t() | nil,
          event: map(),
          since: integer()
        }

  @typedoc "Which of a card's choices an app took, by what it does (`Decision`)."
  @type kind :: :allow_once | :allow_session | :save_rule | :submit | :deny

  @typedoc """
  An app's answer, in the words of the card its asker handed over: the ID its `choice`
  has there, and the `answers` to its fields, each under its field's ID.
  """
  @type answer :: %{kind: kind(), choice: String.t(), answers: map()}

  @typedoc """
  What came of a card. Of an unanswered one `reason` is why nobody's answer counted, and
  `given` the kind of answer that the harness was given, nil where it was given none.
  `call` is the harness's ID of the call, nil where its record did not say which it was. One
  that is no ID history gives a step, of 1 to 128 bytes, is kept as none.
  """
  @type ending :: %{
          required(:outcome) => :allowed | :denied | :unanswered,
          required(:by) => :app | :terminal | nil,
          required(:reason) => atom(),
          optional(:given) => kind() | nil,
          optional(:call) => String.t() | nil
        }

  @typedoc """
  The cards of a session, as an app shows them: those that wait for an answer, and
  apart from them those that were answered and that nothing confirms yet. A card is what
  an app shows of a turn's own (`Decision`), with `opened_at`. One that is answered has
  beside that the `choice` that was sent, by its kind, the `actor` whose it was, and
  `answered_at`.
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
  the ID of its card. The asker then gets `{:terminal_request, id, {:answer, answer}}`
  at most once, with an `t:answer/0`, and says how the card ended (`ended/3`). While that
  card is held, another request of the session with the same tool and input is refused
  (`:already_asked`): what became of the one could be read as the other's.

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

  defp whole?(%{request_id: id, tool: tool, since: since, native_turn: turn} = ask)
       when is_binary(id) and is_binary(tool) and is_integer(since) and
              (is_binary(turn) or is_nil(turn)) do
    match?(%{session: %{}, input: %{}, event: %{}}, ask) and
      Enum.all?(@of_session, &is_binary(ask.session[&1])) and
      match?({:ok, _}, Jason.encode(ask.event))
  end

  defp whole?(_ask), do: false

  @doc """
  The cards of session `task`, and the turn they are under: nil when it has none. Each
  of the two lists is in the order its cards were asked, the oldest first. No two share a
  place in it, though two can share an `opened_at`: so those that stay come in the same
  order at every read. One whose answer is on its way still is in neither list, for ten
  seconds at most, and keeps the turn.
  """
  @spec open(GenServer.server(), map(), String.t()) ::
          {:ok, view()} | {:error, :holder_unavailable}
  def open(server, %{home: _, owner: _} = scope, task) when is_binary(task) do
    GenServer.call(server, {:open, place(scope, task)}, @view_ms)
  catch
    :exit, _reason -> {:error, :holder_unavailable}
  end

  @doc """
  Card `id` of session `task`, while it can be answered. `:already_resolved` for one that
  was, or that the terminal is just now seen to decide, and `:expired_decision` for one
  that nobody holds.
  """
  @spec question(GenServer.server(), map(), String.t(), String.t()) ::
          {:ok, map()} | {:error, :already_resolved | :expired_decision | :holder_unavailable}
  def question(server, %{home: _, owner: _} = scope, task, id)
      when is_binary(task) and is_binary(id) do
    GenServer.call(server, {:question, place(scope, task), id}, @view_ms)
  catch
    :exit, {why, {GenServer, :call, _}} when why in [:noproc, :normal] ->
      {:error, :expired_decision}

    :exit, _reason ->
      {:error, :holder_unavailable}
  end

  @doc """
  The rule that a choice of an open card saves, and the proof that an app read it, which
  an answer with that choice has to carry: `coding_rule_preview`'s fields. The session's
  revision is not read of these or of the answer's (`unrevised/1`), so the one can name
  another than the other. A card that takes no answer has no preview either.
  """
  @spec preview(GenServer.server(), map(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def preview(
        server,
        %{home: _, owner: _} = scope,
        actor,
        %{"task_id" => task, "turn_id" => _, "decision_id" => id} = req
      )
      when is_binary(actor) and is_binary(task) and is_binary(id) do
    GenServer.call(server, {:preview, place(scope, task), actor, req}, @view_ms)
  catch
    :exit, {why, {GenServer, :call, _}} when why in [:noproc, :normal] ->
      unheld(:preview_refused, :inactive)

    :exit, _reason ->
      unheld(:preview_refused, :holder_unavailable)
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
    :exit, {why, {GenServer, :call, _}} when why in [:noproc, :normal] ->
      unheld(:answer_refused, :inactive)

    :exit, _reason ->
      unheld(:answer_refused, :outcome_unknown)
  end

  # Refuses what an app asks of a card that nobody holds, so that there is no request to
  # name.
  defp unheld(state, reason) do
    :ok =
      Telemetry.terminal_request(%{
        request_id: nil,
        vendor: nil,
        state: state,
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

  @doc """
  What came of card `id`. Only the first word on a card counts. An unanswered one always
  comes with `given`: an app's answer can have been taken here and never have reached the
  harness, whose terminal then asks on. A call that an app's answer denied is stored with
  the ending, before that is told.
  """
  @spec ended(GenServer.server(), String.t(), ending()) :: :ok
  def ended(server, id, %{outcome: outcome, by: by, reason: reason} = ending)
      when is_binary(id) and is_atom(reason) and
             ((outcome in [:allowed, :denied] and by in [:app, :terminal]) or
                (outcome == :unanswered and is_nil(by) and ending.given in @given)) do
    GenServer.call(server, {:ended, id, ending}, :infinity)
  catch
    # The holder that comes next ends every card this one held.
    :exit, _reason -> :ok
  end

  @doc """
  Sends the calling process `{:coding_terminal_request, told}` for each change of a card
  of the owner's, once and once it is stored: `state`, which is `:open`, `:answered` as
  an app's answer is taken, `:unconfirmed` or `:ended`, its `decision_id`, `task_id`,
  `turn_id` and `executor_id`, `waiting`, whether a card of the session still waits for
  an answer, and for an ending its `outcome` and `by`. An ending that the store cannot
  take yet is told once it has, while the app that answered heard of it at once.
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
      # The ends that the store could not take, by the ID of their card (`over/2`).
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
    cards = for %{stands: stands} = one when stands in @waits <- held, do: shown(one)
    unconfirmed = for %{stands: :unconfirmed} = one <- held, do: shown(one)
    {:reply, {:ok, %{turn_id: turn_of(held), cards: cards, unconfirmed: unconfirmed}}, s}
  end

  def handle_call({:question, place, id}, _from, s) do
    case Enum.find(of_session(s, place), &(&1.card.id == id)) do
      nil -> {:reply, {:error, :expired_decision}, s}
      %{stands: :open} = held -> {:reply, {:ok, shown(held)}, s}
      _answered -> {:reply, {:error, :already_resolved}, s}
    end
  end

  def handle_call({:preview, place, actor, req}, _from, s) do
    held = held(s, place, req)

    with {:ok, held} <- answerable(s, held, place, req),
         {:ok, preview} <- Decision.preview(held.card, unrevised(req), actor) do
      {:reply, {:ok, preview}, s}
    else
      {:error, reason} -> {:reply, refused(s, held, :preview_refused, reason), s}
    end
  end

  def handle_call({:answer, place, actor, req}, from, s) do
    held = held(s, place, req)

    case answered(s, held, place, actor, req) do
      {:ok, given} ->
        send(held.asker, {:terminal_request, held.card.id, {:answer, given}})
        answer = %{choice: given.kind, actor: actor, answered_at: s.clock.()}
        held = %{held | stands: :answered, from: from, answer: answer}
        s = put_in(s.cards[held.card.id], held)
        :ok = tell(s, held, %{state: :answered})
        {:noreply, s}

      {:error, reason} ->
        {:reply, refused(s, held, :answer_refused, reason), s}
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
        s = put_in(s.cards[id], %{held | stands: :unconfirmed, from: nil})
        :ok = moved(s, held)
        :ok = point(s, held, %{state: :answer_unconfirmed})
        GenServer.reply(held.from, {:error, :outcome_unknown})
        :ok = tell(s, held, %{state: :unconfirmed})
        {:reply, :ok, s}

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
         :ok <- offered(ask.event),
         {:ok, turn} <- turn(s, others, ask),
         {:ok, card} <- card(ask, turn),
         {:ok, at} <- stored(s.store, {:ask, session, row(card, ask)}) do
      waits = %{card: card, opened_at: at, stands: :open, answer: nil, from: nil}
      {:ok, Map.merge(asked(ask), waits)}
    end
  end

  defp asked(ask), do: Map.take(ask, [:request_id, :session, :tool, :input, :since])

  defp room(s, others, ask) do
    cond do
      Enum.any?(others, &same?(&1, ask)) -> {:error, :already_asked}
      length(others) >= @most_of_a_session -> {:error, :session_full}
      map_size(s.cards) >= @most -> {:error, :full}
      true -> :ok
    end
  end

  defp same?(held, ask), do: held.tool === ask.tool and held.input === ask.input

  # What else a card needs, its fields and a rule's details among it, `Decision` asks for.
  defp offered(%{"choices" => [_ | _] = choices}) do
    if Enum.all?(choices, &match?(%{"kind" => kind} when kind in @choices, &1)),
      do: :ok,
      else: {:error, :unsupported_card}
  end

  defp offered(_event), do: {:error, :unsupported_card}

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

  defp held(s, place, req),
    do: Enum.find(of_session(s, place), &(&1.card.id == req["decision_id"]))

  # The card that `req` names, while an answer to it can be taken.
  defp answerable(s, nil, place, req) do
    case stored(s.store, {:asked, place, req["decision_id"]}) do
      {:ok, true} -> {:error, :already_resolved}
      {:ok, false} -> {:error, :inactive}
      {:error, reason} -> {:error, reason}
    end
  end

  defp answerable(_s, %{stands: stands}, _place, _req) when stands != :open,
    do: {:error, :already_resolved}

  defp answerable(_s, held, _place, req) do
    if held.card.view.turn_id == req["turn_id"], do: {:ok, held}, else: {:error, :wrong_turn}
  end

  defp answered(s, held, place, actor, req) do
    with {:ok, held} <- answerable(s, held, place, req),
         {:ok, response} <- Decision.answer(held.card, unrevised(req), actor),
         {:ok, :claimed} <-
           stored(
             s.store,
             {:claim, held.session, row(held.card, held), actor, req["request_id"]}
           ) do
      kind = @kinds[held.card.choices[req["choice_id"]]["kind"]]
      {:ok, %{kind: kind, choice: response.choice, answers: response.answers}}
    end
  end

  # `Decision` binds the proof that a rule was read to the revision it was read at. The
  # terminal's own steps and its other cards move the row while a person reads, and the
  # digest is of this one request, so for a card held here the revision is left out.
  defp unrevised(req), do: Map.delete(req, "expected_rev")

  defp refused(s, held, state, reason) do
    :ok = logged(state, reason)
    if held, do: refused_of(s, held, state, reason), else: unheld(state, reason)
  end

  defp refused_of(s, held, state, reason) do
    :ok = point(s, held, %{state: state, reason: reason})
    {:error, reason}
  end

  # A point has a word of Fermix's own. What the store says of a fault is only here.
  defp logged(_state, reason) when is_atom(reason), do: :ok

  defp logged(:answer_refused, reason) do
    Logger.error("An app's answer to a request for approval was not taken: #{inspect(reason)}")
  end

  defp logged(:preview_refused, reason) do
    Logger.error("An app was not shown the rule of a request for approval: #{inspect(reason)}")
  end

  # An app reads the list of these again at the row's next revision.
  defp moved(s, held) do
    case stored(s.store, {:unconfirmed, held.session, row(held.card, held)}) do
      {:ok, _moved_or_gone} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "An answer that nothing confirms yet did not move its session's row: #{inspect(reason)}"
        )
    end
  end

  # --- a card ends ------------------------------------------------------------------

  # Written before it is told, since who hears it reads the session's row. The app that
  # answered hears what came of its answer whether or not the store could take it.
  defp finish(s, held, ending) do
    Process.demonitor(held.ref, [:flush])
    s = %{s | cards: Map.delete(s.cards, held.card.id)}
    over = over(held, ending)
    written = stored(s.store, over.the_end)
    if held.from, do: GenServer.reply(held.from, told(ending))
    :ok = point(s, held, Map.put(ending, :state, :ended))

    case written do
      {:ok, _ended_or_gone} ->
        :ok = signal(s, over.row, over.told)
        s

      {:error, reason} ->
        due(put_in(s.unwritten[held.card.id], over), reason)
    end
  end

  # An ending, with no more of its card than it takes to write it and to tell it.
  defp over(held, ending) do
    state = if ending.outcome == :unanswered, do: "expired", else: "resolved"
    session = Map.take(held.session, [:home, :owner, :executor_id, :task_id])
    card = %{decision_id: held.card.id, turn_id: held.card.view.turn_id}

    %{
      the_end: {:end, session, Map.put(card, :denied, denied(ending)), state},
      row: Map.merge(session, card),
      told: ending |> Map.take([:outcome, :by]) |> Map.put(:state, :ended)
    }
  end

  # The call that an app's answer denied, where it is known. Such an answer that nothing
  # confirms denied it as well: the harness was given it, and nothing says otherwise. One
  # that the harness was not given counts as little as one that another decision beat. Of
  # an asker that is lost nobody knows either thing.
  defp denied(%{outcome: :denied, by: :app} = ending), do: call(ending)
  defp denied(%{outcome: :unanswered, given: :deny} = ending), do: call(ending)
  defp denied(_ending), do: nil

  defp call(%{call: id}) when is_binary(id) and byte_size(id) in 1..128, do: id
  defp call(_ending), do: nil

  defp told(%{by: :app}), do: {:ok, %{accepted: true}}
  defp told(%{by: :terminal}), do: {:error, :already_resolved}
  defp told(%{outcome: :unanswered}), do: {:error, :outcome_unknown}

  defp unanswered(reason), do: %{outcome: :unanswered, by: nil, reason: reason}

  # --- what nobody holds any more ---------------------------------------------------

  # The ends this holder knows are written as they were, and only then is a card that
  # nobody holds one whose asker is lost.
  defp sweep(s) do
    {written, s} = late(s, Map.keys(s.unwritten))

    with :ok <- written,
         {:ok, lost} <- stored(s.store, {:expire, Map.keys(s.cards)}) do
      Enum.each(lost, &lost(s, &1))
      %{s | left: @retries}
    else
      # There is no store here, and so nothing in it.
      {:error, :no_coding_agent} -> %{s | left: @retries, unwritten: %{}}
      {:error, reason} -> due(s, reason)
    end
  end

  # Each is told as it is written, and is kept no longer, so it is told once.
  defp late(s, []), do: {:ok, s}

  defp late(s, [id | ids]) do
    {over, unwritten} = Map.pop!(s.unwritten, id)

    case stored(s.store, over.the_end) do
      {:ok, _ended_or_gone} ->
        s = %{s | unwritten: unwritten}
        :ok = signal(s, over.row, over.told)
        late(s, ids)

      {:error, reason} ->
        {{:error, reason}, s}
    end
  end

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
        "(#{inspect(reason)}): the rows of their sessions stay as they are until Fermix " <>
        "starts again"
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

  # The home's own part comes last: a store of its own, read by a process of its own.
  defp signal(s, row, more) do
    ids = Map.take(row, [:executor_id, :task_id, :turn_id, :decision_id])
    others = of_session(s, place(row, row.task_id))
    waiting = %{waiting: Enum.any?(others, &(&1.stands in @waits))}
    told = ids |> Map.merge(waiting) |> Map.merge(more)
    :ok = Activity.signal([registry: s.registry], key(row), {:coding_terminal_request, told})
    Follow.reconcile(registry: s.registry)
  end

  defp stored(store, op), do: MachineStore.operation({:turn, {:terminal, op}}, server: store)
end
