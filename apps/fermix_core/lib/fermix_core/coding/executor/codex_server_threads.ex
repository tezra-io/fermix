defmodule FermixCore.Coding.Executor.CodexServerThreads do
  @moduledoc """
  The threads Codex's server has loaded, as `CodexServerState` knows them: which session
  each belongs to, whether it is at work, and whether this connection follows it. Pure, as
  all of that state.

  A thread is a session, or a helper that one started, and then its parents lead up to the
  session. Whether the session is one the owner can answer in Fermix is `TerminalRequests`'s
  to say. Of a thread that belongs to no such session only its place is kept: its ID, its
  parent, its name if it is a helper, and whether it is at work. What is said in it is not.

  A thread is followed while it is at work and no longer: whoever follows one keeps it
  loaded, and locked for every other program. The server makes this connection a follower
  of a helper by itself as the helper starts, so those are let go of too.

  What a session asked without holding its turn is found in its newest items, which are
  read back to the owner's last message that is no answer to such a question, whenever some
  of them can have been missed.
  """
  alias FermixCore.Coding.Executor.CodexServerAsks
  alias FermixCore.Coding.Executor.CodexServerCalls

  # A helper's helper is a few levels down at most.
  @most_up 8
  # An item can hold all that a command wrote, so a page has few of them.
  @page 20
  @pages 10

  # `known` is whether the server said what the thread is, `check` whether it is time to
  # ask whose session it is, and `stale` whether items of it can have been missed. `follow`
  # is `:heard` where the server made this connection a follower unasked.
  @new %{
    status: nil,
    known: :no,
    parent: nil,
    name: nil,
    ephemeral: false,
    session: nil,
    check: :due,
    follow: :no,
    turn: nil,
    changes: %{},
    stale: true,
    reading: nil
  }

  @type owner :: {:ours, String.t(), map()} | {:other, atom() | nil} | :unknown

  # --- what the server says ---------------------------------------------------------

  @doc "A thread the server has loaded."
  @spec loaded(map(), String.t()) :: map()
  def loaded(state, id), do: change(state, id, & &1)

  @doc "A thread in full, as `thread/started` and `thread/read` have it."
  @spec described(map(), map()) :: map()
  def described(state, %{"id" => id} = thread) when is_binary(id) do
    state
    |> change(id, fn known ->
      %{
        known
        | known: :yes,
          parent: text(thread["parentThreadId"]),
          name: text(thread["agentNickname"]),
          ephemeral: thread["ephemeral"] == true
      }
    end)
    |> first_status(id, thread["status"])
  end

  def described(state, _thread), do: state

  defp text(value), do: if(is_binary(value), do: value)

  # What a reply says of it can be older than what the server said meanwhile.
  defp first_status(state, id, %{"type" => _} = status) do
    if state.threads[id].status, do: state, else: status(state, id, status)
  end

  defp first_status(state, _id, _none), do: state

  @doc "Whether a thread is at work, at rest or unloaded, as `thread/status/changed` says it."
  @spec status(map(), String.t(), map()) :: map()
  def status(state, id, %{"type" => type}) do
    now = stands(type)
    change(state, id, &moved(&1, &1.status, now))
  end

  def status(state, _id, _status), do: state

  # One in which the server met an error is at rest: its turn is over.
  defp stands("active"), do: :active
  defp stands("notLoaded"), do: :gone
  defp stands(_idle_or_error), do: :rest

  defp moved(thread, now, now), do: thread

  # Its session can have changed hands since it last worked, and what was said until this
  # connection follows it can only be read back.
  defp moved(thread, _before, :active) do
    stale = if thread.follow == :yes, do: thread.stale, else: true
    %{thread | status: :active, check: :due, stale: stale}
  end

  defp moved(thread, _before, now) do
    follow = if thread.follow == :refused, do: :no, else: thread.follow
    %{thread | status: now, follow: follow, changes: %{}}
  end

  @doc """
  Something that only a follower is told came for a thread, with the turn it is of. One
  that is being let go of can still have some on its way.
  """
  @spec heard(map(), String.t(), String.t() | nil) :: map()
  def heard(state, id, turn) do
    change(state, id, fn thread ->
      follow = if thread.follow == :no, do: :heard, else: thread.follow
      newest(%{thread | follow: follow}, text(turn))
    end)
  end

  defp newest(thread, nil), do: thread
  defp newest(%{reading: nil} = thread, turn), do: %{thread | turn: turn}

  # A page that was asked for before has an older turn first.
  defp newest(thread, turn), do: %{thread | turn: turn, reading: %{thread.reading | turn: turn}}

  @doc "The files an item of a thread would change, for the request that is about that item."
  @spec changes(map(), String.t(), String.t(), list()) :: map()
  def changes(state, id, item, changes) when is_binary(item) and is_list(changes),
    do: change(state, id, &put_in(&1.changes[item], changes))

  def changes(state, _id, _item, _none), do: state

  @doc "An item that is done needs nothing of its changes any more."
  @spec done(map(), String.t(), term()) :: map()
  def done(state, id, item),
    do: change(state, id, &%{&1 | changes: Map.delete(&1.changes, item)})

  @doc "The owner sent a message: a page that was asked for before does not have it."
  @spec overtaken(map(), String.t()) :: map()
  def overtaken(state, id) do
    change(state, id, fn
      %{reading: nil} = thread -> thread
      thread -> %{thread | stale: true, reading: %{thread.reading | void: true}}
    end)
  end

  # --- what the server replies ------------------------------------------------------

  @doc "The reply to one of this module's calls."
  @spec replied(map(), {atom(), String.t()}, {:ok, map()} | {:error, map()}) :: map()
  def replied(state, {_what, id}, _reply) when not is_map_key(state.threads, id), do: state

  def replied(state, {:read, id}, {:ok, %{"thread" => %{"id" => id} = thread}}),
    do: described(state, thread)

  # One that nothing else says is loaded is not.
  def replied(state, {:read, id}, _refused),
    do: change(state, id, &%{&1 | known: :refused, status: &1.status || :gone})

  # Some of what was said came before the server took this connection for a follower.
  def replied(state, {:follow, id}, {:ok, _thread}),
    do: change(state, id, &%{&1 | follow: :yes, stale: true})

  def replied(state, {:follow, id}, {:error, _refused}) do
    state
    |> CodexServerCalls.log_once(:not_followed)
    |> change(id, &%{&1 | follow: if(&1.status == :active, do: :refused, else: :no)})
  end

  def replied(state, {:leave, id}, _reply), do: change(state, id, &%{&1 | follow: :no})

  def replied(state, {:back, id}, reply) do
    {reading, state} = pop_reading(state, id)

    case reply do
      # The thread was unloaded since, or an owner's message overtook the page.
      _any when is_nil(reading) or reading.void -> state
      {:ok, %{"data" => entries} = page} when is_list(entries) -> page(state, id, reading, page)
      _refused -> change(state, id, &%{&1 | stale: &1.stale || :failed})
    end
  end

  defp pop_reading(state, id) do
    reading = state.threads[id].reading
    {reading, change(state, id, &%{&1 | reading: nil})}
  end

  # --- reading back -----------------------------------------------------------------

  # Newest first, up to a message of the owner's: what was asked before it is answered.
  defp page(state, id, reading, %{"data" => entries} = page) do
    turn = reading.turn || first_turn(entries)
    state = change(state, id, &%{&1 | turn: turn || &1.turn})
    {how, reading} = walk(state, id, entries, %{reading | turn: turn})

    case {how, page["nextCursor"], reading.left} do
      {:more, cursor, left} when is_binary(cursor) and left > 0 ->
        ask_back(state, id, reading, cursor)

      _over ->
        over = answered(how, reading)
        CodexServerAsks.read_back(state, id, reading.found, over, reading.parts)
    end
  end

  # Without a message of the owner's in what was read, nothing says what was answered.
  defp answered(:message, reading), do: reading.open -- Enum.map(reading.found, & &1.key)
  defp answered(:more, _reading), do: []

  defp first_turn([%{"turnId" => turn} | _]), do: text(turn)
  defp first_turn(_none), do: nil

  # The oldest question ends up first. `:message` where the owner's last one was met.
  defp walk(state, id, entries, reading) do
    Enum.reduce_while(entries, {:more, reading}, fn entry, {:more, reading} ->
      case CodexServerAsks.read(state, id, entry) do
        :message -> {:halt, {:message, reading}}
        {:question, asked} -> {:cont, {:more, %{reading | found: [asked | reading.found]}}}
        {:answers, parts} -> {:cont, {:more, %{reading | parts: parts ++ reading.parts}}}
        :nothing -> {:cont, {:more, reading}}
      end
    end)
  end

  defp ask_back(state, id, reading, cursor) do
    params = %{
      "threadId" => id,
      "limit" => @page,
      "sortDirection" => "desc",
      "cursor" => cursor,
      "deferImages" => true
    }

    state
    |> change(id, &%{&1 | reading: %{reading | left: reading.left - 1}})
    |> CodexServerCalls.call({:back, id}, "thread/items/list", params)
  end

  # --- whose a thread is ------------------------------------------------------------

  @doc "What the store said of the session `id` (`TerminalRequests.session/3`)."
  @spec session(map(), String.t(), {:ok, map()} | {:error, term()}) :: map()
  def session(state, id, _said) when not is_map_key(state.threads, id), do: state

  def session(state, id, said),
    do: change(state, id, &%{&1 | check: :no, session: latest(&1.session, said)})

  # A store that could not say leaves it as it was.
  defp latest({:ok, _} = before, {:error, reason}) when not is_atom(reason), do: before
  defp latest(_before, {:error, reason}) when not is_atom(reason), do: {:error, :unavailable}
  defp latest(_before, said), do: said

  @doc "The session a thread belongs to, where that is one the owner can answer in Fermix."
  @spec owner(map(), String.t()) :: owner()
  def owner(state, id) do
    with {:ok, root} <- root(state.threads, id, @most_up) do
      case state.threads[root] do
        %{ephemeral: true} -> {:other, nil}
        %{session: {:ok, session}} -> {:ours, root, session}
        %{session: {:error, reason}} -> {:other, reason}
        %{session: nil} -> :unknown
      end
    else
      :none -> {:other, nil}
      _not_known_yet -> :unknown
    end
  end

  defp root(threads, id, left) do
    case threads[id] do
      nil -> {:missing, id}
      %{known: :yes, parent: nil} -> {:ok, id}
      %{known: :yes, parent: parent} when left > 0 -> root(threads, parent, left - 1)
      %{known: known} when known in [:no, :asked] -> :waiting
      _refused_or_too_far_up -> :none
    end
  end

  # --- what is to be done -----------------------------------------------------------

  @doc "A look: what was refused is tried again, and what can have changed is asked again."
  @spec look(map()) :: map()
  def look(state) do
    each(state, fn state, id ->
      change(state, id, fn thread ->
        %{
          thread
          | known: if(thread.known == :refused, do: :no, else: thread.known),
            check: if(match?({:error, _}, thread.session), do: :due, else: thread.check),
            follow: if(thread.follow == :refused, do: :no, else: thread.follow),
            stale: thread.stale != false
        }
      end)
    end)
  end

  @doc "Asks what is not known yet: of a thread what it is, and of a session whose."
  @spec learn(map()) :: map()
  def learn(state), do: state |> each(&parents/2) |> each(&learn/2)

  defp parents(state, id) do
    case loaded?(state.threads[id]) && root(state.threads, id, @most_up) do
      {:missing, parent} -> loaded(state, parent)
      _found_or_waiting -> state
    end
  end

  defp loaded?(thread), do: thread.status in [nil, :active, :rest]

  defp learn(state, id) do
    case state.threads[id] do
      %{known: :no} ->
        state
        |> change(id, &%{&1 | known: :asked})
        |> CodexServerCalls.call({:read, id}, "thread/read", %{"threadId" => id})

      %{known: :yes, parent: nil, ephemeral: false, check: :due} ->
        state
        |> change(id, &%{&1 | check: :asked})
        |> CodexServerCalls.emit({:session, id})

      _known_or_asked ->
        state
    end
  end

  @doc "Follows what is at work and the owner's, lets go of the rest, and reads back."
  @spec follow(map()) :: map()
  def follow(state), do: state |> each(&follow/2) |> kept()

  defp follow(state, id) do
    thread = state.threads[id]

    case {thread.status, owner(state, id)} do
      {:active, {:ours, root, _session}} -> state |> start(id, thread) |> back(id, root)
      {nil, _owner} -> state
      {:active, :unknown} -> state
      {:rest, {:ours, root, _session}} -> state |> let_go(id, thread) |> back(id, root)
      {_status, {:other, _reason}} -> state |> let_go(id, thread) |> forget(id)
      _at_rest_or_gone -> let_go(state, id, thread)
    end
  end

  defp start(state, id, %{follow: follow}) when follow in [:no, :heard] do
    params = %{"threadId" => id, "excludeTurns" => true}

    state
    |> change(id, &%{&1 | follow: :asked})
    |> CodexServerCalls.call({:follow, id}, "thread/resume", params)
  end

  defp start(state, _id, _thread), do: state

  # What became of a request is told to followers alone.
  defp let_go(state, id, %{follow: follow}) when follow in [:yes, :heard] do
    if CodexServerAsks.awaited?(state, id) do
      state
    else
      state
      |> change(id, &%{&1 | follow: :leaving})
      |> CodexServerCalls.call({:leave, id}, "thread/unsubscribe", %{"threadId" => id})
    end
  end

  defp let_go(state, _id, _thread), do: state

  # Should it become the owner's, it is read from the start.
  defp forget(state, id), do: change(state, id, &%{&1 | turn: nil, changes: %{}, stale: true})

  # What is read of a session at work is read once it is followed, so that nothing falls
  # between the two.
  defp back(state, id, id) do
    case state.threads[id] do
      %{status: :rest} -> reread(state, id)
      %{follow: follow} when follow in [:yes, :refused] -> reread(state, id)
      _not_followed_yet -> state
    end
  end

  # A helper asks nothing in this way, but its card stands under the turn of its session,
  # which can have been unloaded before this connection heard anything of it.
  defp back(state, _helper, root) do
    case state.threads[root] do
      %{status: :gone, turn: nil} -> reread(state, root)
      _known_or_read_as_itself -> state
    end
  end

  defp reread(state, id) do
    case state.threads[id] do
      %{stale: true, reading: nil} ->
        open = CodexServerAsks.questions(state, id)
        reading = %{open: open, found: [], parts: [], left: @pages, turn: nil, void: false}
        state |> change(id, &%{&1 | stale: false}) |> ask_back(id, reading, nil)

      _read_or_reading ->
        state
    end
  end

  # An unloaded thread is kept for as long as a helper of it is loaded.
  defp kept(state) do
    needed =
      for {id, thread} <- state.threads,
          loaded?(thread),
          up <- line(state.threads, id, @most_up),
          into: MapSet.new(),
          do: up

    gone? = fn {id, thread} ->
      not MapSet.member?(needed, id) and thread.follow == :no and
        not CodexServerAsks.any?(state, id)
    end

    %{state | threads: Map.reject(state.threads, gone?)}
  end

  defp line(threads, id, left) do
    case threads[id] do
      %{parent: parent} when is_binary(parent) and left > 0 ->
        [id | line(threads, parent, left - 1)]

      _session ->
        [id]
    end
  end

  # --- the threads themselves -------------------------------------------------------

  defp each(state, step), do: Enum.reduce(Map.keys(state.threads), state, &step.(&2, &1))

  defp change(state, id, how),
    do: %{state | threads: Map.update(state.threads, id, how.(@new), how)}
end
