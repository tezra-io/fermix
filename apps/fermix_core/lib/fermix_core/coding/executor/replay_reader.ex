defmodule FermixCore.Coding.Executor.ReplayReader do
  @moduledoc """
  What the program of a harness said of one open session, kept for a while. Such a program
  says a session whole or not at all, so an older page and a step that is opened whole come
  from this copy, and the newest page is of a copy made for it: another program may have
  written in the session since.

  A session has one reader. It makes a copy in a process of its own and never waits for one,
  so a program that hangs keeps nobody from the copy there is. Whoever asks for a new copy
  while one is made gets the one after it, which may be another's too. A copy that failed
  leaves the last one as it was. The reader ends once nobody has read for `@idle_ms`, and one
  that has no copy ends at once.
  """
  use GenServer, restart: :temporary
  require Logger

  @idle_ms 120_000
  # The copy that is being made, and the one after it (`ProgramSessions`), each with its
  # program's start and end.
  @call_ms 240_000
  # A reader on its way out is asked for no copy: the next one is.
  @tries 3

  @typedoc "One record of the session, by its place: `place` names it, and the rest is its maker's."
  @type entry :: %{required(:place) => term(), optional(atom()) => term()}
  @typedoc "Makes a copy: every entry of the session, the newest first."
  @type copy :: (-> {:ok, [entry()]} | {:error, atom()})

  @doc "The session's reader, with a copy that was begun after this was asked."
  @spec newest(term(), copy(), keyword()) :: {:ok, pid()} | {:error, atom()}
  def newest(session, copy, opts) when is_function(copy, 0) and is_list(opts),
    do: asked({:newest, copy}, session, opts, @tries)

  @doc "The session's reader, with the copy it has. One that has none makes it first."
  @spec kept(term(), copy(), keyword()) :: {:ok, pid()} | {:error, atom()}
  def kept(session, copy, opts) when is_function(copy, 0) and is_list(opts),
    do: asked({:kept, copy}, session, opts, @tries)

  @doc """
  At most `count` entries of the copy from the one at `place` back, nil for the newest, and
  the place of the next one, nil where the session starts. A session with nothing in it has
  none. A place the copy does not have is `:stale_page`.
  """
  @spec back(pid(), term() | nil, pos_integer()) ::
          {:ok, [entry()], term() | nil} | {:error, :stale_page}
  def back(reader, place, count) when is_pid(reader) and is_integer(count) and count > 0 do
    with :gone <- call(reader, {:back, place, count}), do: {:error, :stale_page}
  end

  defp asked(_ask, _session, _opts, 0), do: {:error, :history_unavailable}

  defp asked(ask, session, opts, left) do
    with {:ok, reader} <- reader(session, opts) do
      case call(reader, ask) do
        :ok -> {:ok, reader}
        :gone -> asked(ask, session, opts, left - 1)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp call(reader, ask) do
    GenServer.call(reader, ask, @call_ms)
  catch
    :exit, {:timeout, {GenServer, :call, _}} -> {:error, :executor_timeout}
    :exit, {_ended, {GenServer, :call, _}} -> :gone
  end

  defp reader(session, opts) do
    name = {:via, Registry, {Keyword.get(opts, :active, FermixCore.Coding.Active), key(session)}}

    case DynamicSupervisor.start_child(readers(opts), {__MODULE__, name}) do
      {:ok, reader} -> {:ok, reader}
      {:error, {:already_started, reader}} -> {:ok, reader}
      {:error, :max_children} -> {:error, :executor_busy}
      # The registry of its name goes with the execution runtime, and it comes back.
      {:error, _reason} -> {:error, :executor_unavailable}
    end
  catch
    # So does the supervisor of the readers.
    :exit, {_reason, {GenServer, :call, _}} -> {:error, :executor_unavailable}
  end

  defp readers(opts), do: Keyword.get(opts, :replays, FermixCore.Coding.Replays)
  defp key(session), do: {:replay_reader, :crypto.hash(:sha256, :erlang.term_to_binary(session))}

  @spec start_link(GenServer.name()) :: GenServer.on_start()
  def start_link(name), do: GenServer.start_link(__MODULE__, [], name: name)

  @impl true
  def init([]) do
    # A copy that ends without a word is one that failed. It ends with its reader.
    Process.flag(:trap_exit, true)
    # A formatted failure must never include a session's words.
    Process.flag(:sensitive, true)
    {:ok, waiting(%{entries: nil, making: nil, asked: [], later: [], idle: nil})}
  end

  @impl true
  def handle_call({:newest, copy}, from, %{making: nil} = s),
    do: {:noreply, make(%{s | asked: [from]}, copy)}

  def handle_call({:newest, copy}, from, s),
    do: {:noreply, %{s | later: [{from, copy} | s.later]}}

  def handle_call({:kept, _copy}, _from, %{entries: entries} = s) when is_list(entries),
    do: {:reply, :ok, waiting(s)}

  def handle_call({:kept, copy}, from, %{making: nil} = s),
    do: {:noreply, make(%{s | asked: [from]}, copy)}

  def handle_call({:kept, _copy}, from, s), do: {:noreply, %{s | asked: [from | s.asked]}}

  def handle_call({:back, place, count}, _from, s),
    do: {:reply, taken(from(s.entries || [], place), count), waiting(s)}

  @impl true
  def handle_info({:made, pid, result}, %{making: pid} = s), do: made(s, result)

  def handle_info({:EXIT, pid, reason}, %{making: pid} = s) do
    Logger.warning("The copy of a session ended without an answer: #{inspect(reason)}")
    made(s, {:error, :history_unavailable})
  end

  def handle_info({:idle, token}, %{making: nil, idle: {_timer, token}} = s),
    do: {:stop, :normal, s}

  def handle_info(_stale, s), do: {:noreply, s}

  defp make(s, copy) do
    reader = self()

    pid =
      spawn_link(fn ->
        Process.flag(:sensitive, true)
        send(reader, {:made, self(), copy.()})
      end)

    %{s | making: pid}
  end

  defp made(s, result) do
    {answer, entries} =
      case result do
        {:ok, entries} -> {:ok, entries}
        {:error, reason} -> {{:error, reason}, s.entries}
      end

    for from <- s.asked, do: GenServer.reply(from, answer)
    next(%{s | entries: entries, making: nil, asked: []})
  end

  defp next(%{later: [{_from, copy} | _] = later} = s) do
    asked = for {from, _copy} <- later, do: from
    {:noreply, make(%{s | asked: asked, later: []}, copy)}
  end

  defp next(%{entries: nil} = s), do: {:stop, :normal, s}
  defp next(s), do: {:noreply, waiting(s), :hibernate}

  # Only a place is stale. The newest entry of a session with none is no place.
  defp from(entries, nil), do: {:ok, entries}

  defp from(entries, place) do
    case Enum.drop_while(entries, &(&1.place != place)) do
      [] -> {:error, :stale_page}
      entries -> {:ok, entries}
    end
  end

  defp taken({:error, reason}, _count), do: {:error, reason}

  defp taken({:ok, entries}, count) do
    {taken, rest} = Enum.split(entries, count)
    next = with [entry | _] <- rest, do: entry.place, else: ([] -> nil)
    {:ok, taken, next}
  end

  # From the last time it was read.
  defp waiting(s) do
    with {timer, _token} <- s.idle, do: Process.cancel_timer(timer)
    token = make_ref()
    %{s | idle: {Process.send_after(self(), {:idle, token}, @idle_ms), token}}
  end
end
