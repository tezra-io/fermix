defmodule FermixCore.Coding.Executor.CodexServer do
  @moduledoc """
  The Codex sessions the owner runs in a terminal ask here as well as there. Every Codex
  terminal is a client of one server that the first of them starts, and this process is one
  more: it hears what the owner's sessions ask, has `TerminalRequests` hold a card of each,
  and gives the server the answer that comes back. It is the asker of all of them.

  What is asked, and what follows from each message of the server's, is `CodexServerState`'s
  to say. This process only does it, in order: it writes, sets a time, asks the store whose
  a session is, and tells the holder. The connection is `CodexServerSocket`.

  Every five seconds it looks: for the server while it has none, which is usual and silent,
  and else for what can have changed. A connection that is lost, that says something no
  server of Codex's says or that misses a limit is let go of, with every card of it, and the
  next look finds the server again and what still waits there. Where that goes wrong again
  within a minute it looks less and less often, every five minutes at last, since each time
  all the cards begin anew. A fault is logged once as it starts, and once when a connection
  has stood for a minute after it. Nothing of what is asked or whose it is is in any log.

  Nothing is installed in Codex and nothing of its files is changed, so there is no switch:
  it runs while Code is on. On a computer that is linked to another home it does not, since
  a card of such a terminal cannot reach that home's apps.

  It stands under a `RestartGuard`: should it end, it is started again a minute later, and
  nothing beside it is restarted.
  """
  use GenServer
  require Logger

  alias FermixCore.Coding.Executor.CodexServerSocket
  alias FermixCore.Coding.Executor.CodexServerState
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.RestartGuard
  alias FermixCore.Coding.Executor.TerminalRequests
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Telemetry
  alias FermixCore.Home.Role

  @every_ms 5_000
  @upgrade_ms 5_000
  # Looks after which a connection counts as one that stands, and the faults in a row after
  # which the wait between two connections grows no more: 63 looks.
  @steady 12
  @most_faults 7
  # A card that ends and a point that is counted do not need the connection they came from.
  @of_connection [:send, :timer, :session, :hold]

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    Supervisor.child_spec({RestartGuard, {__MODULE__, opts}},
      id: __MODULE__,
      shutdown: :infinity
    )
  end

  @doc """
  Options: `:name`, `:store`, `:holder` (the `TerminalRequests` that holds the cards),
  `:sources` (the Codex homes that Code reads, each with its `dir`), `:enabled?`, `:linked?`,
  `:home` (the owner's home folder), `:now` (monotonic ms) and `:schedule`
  (`(message, ms) -> term`).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @impl true
  def init(opts) do
    # It holds what the owner's sessions want to run.
    Process.flag(:sensitive, true)

    state = %{
      opts: Keyword.take(opts, [:store, :enabled?]),
      holder: Keyword.get(opts, :holder, TerminalRequests),
      sources: Keyword.get(opts, :sources, fn -> Index.watched("codex") end),
      linked?:
        Keyword.get_lazy(opts, :linked?, fn -> match?(%{role: :device}, Role.booted()) end),
      now: Keyword.get(opts, :now, fn -> System.monotonic_time(:millisecond) end),
      schedule: Keyword.get(opts, :schedule, &Process.send_after(self(), &1, &2)),
      core: CodexServerState.new(Keyword.get_lazy(opts, :home, &System.user_home/0)),
      # The connection, with what its timers carry, and whether the server took it.
      socket: nil,
      ref: nil,
      upgraded: false,
      # The looks it has stood since then, nil before.
      stood: nil,
      # Of connections that the server took, those in a row that went wrong within a
      # minute, and the looks to leave out before the next.
      faults: 0,
      wait: 0,
      # The holder that has the cards, and the monitor on it.
      watching: nil,
      look: nil,
      # What was logged as it started, until a connection stands again.
      trouble: nil
    }

    {:ok, scheduled(state)}
  end

  @impl true
  def handle_info({:look, token}, %{look: token} = s) when is_reference(token),
    do: {:noreply, s |> looked() |> scheduled()}

  def handle_info({:timer, ref, :upgrade}, %{ref: ref, upgraded: upgraded} = s)
      when is_reference(ref),
      do: {:noreply, if(upgraded, do: s, else: fault(s, :no_upgrade))}

  def handle_info({:timer, ref, name}, %{ref: ref} = s) when is_reference(ref),
    do: {:noreply, step(s, &CodexServerState.timer(&1, name, s.now.()))}

  def handle_info({:terminal_request, card, {:answer, answer}}, s),
    do: {:noreply, step(s, &CodexServerState.answered(&1, card, answer, s.now.()))}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{watching: {_holder, ref}} = s),
    do: {:noreply, step(%{s | watching: nil}, &CodexServerState.holder_gone/1)}

  def handle_info(message, %{socket: %{}} = s) do
    case CodexServerSocket.stream(s.socket, message) do
      {:ok, socket, said} -> {:noreply, Enum.reduce(said, %{s | socket: socket}, &heard/2)}
      {:down, reason, said} -> {:noreply, said |> Enum.reduce(s, &heard/2) |> fault(reason)}
      :unknown -> {:noreply, s}
    end
  end

  def handle_info(_stale, s), do: {:noreply, s}

  # A crash report and `:sys.get_status/1` show how much is asked, never what or in which
  # session. The last message can carry one too.
  @impl true
  def format_status(status) do
    status
    |> Map.replace(:message, :redacted)
    |> Map.replace_lazy(:state, &printable/1)
  end

  defp printable(s),
    do: %{s | core: CodexServerState.printable(s.core), socket: not is_nil(s.socket)}

  # --- a look -----------------------------------------------------------------------

  defp scheduled(s) do
    token = make_ref()
    _timer = s.schedule.({:look, token}, @every_ms)
    %{s | look: token}
  end

  defp looked(%{linked?: true} = s), do: s

  defp looked(s) do
    cond do
      not Protocol.available?(s.opts) -> %{closed(s, :coding_off) | faults: 0, wait: 0}
      is_nil(s.socket) and s.wait > 0 -> %{s | wait: s.wait - 1}
      is_nil(s.socket) -> connected(s)
      s.upgraded -> s |> stood() |> step(&CodexServerState.look(&1, s.now.()))
      # Its own limit ends one that the server does not take.
      true -> s
    end
  end

  defp stood(%{stood: @steady} = s), do: recovered(%{s | faults: 0})
  defp stood(%{stood: looks} = s) when is_integer(looks), do: %{s | stood: looks + 1}
  defp stood(s), do: s

  defp connected(s) do
    with {:ok, dir} <- codex_home(s),
         {:ok, path} <- CodexServerSocket.find(dir),
         {:ok, socket} <- CodexServerSocket.open(path) do
      ref = make_ref()
      _timer = s.schedule.({:timer, ref, :upgrade}, @upgrade_ms)
      %{s | socket: socket, ref: ref, upgraded: false}
    else
      :none -> s
      {:error, reason} -> fault(s, reason)
    end
  end

  # The one Codex home of this account, for every Fermix home that reads it.
  defp codex_home(s) do
    case Enum.uniq(for %{dir: dir} <- s.sources.(), do: dir) do
      [] -> :none
      [dir | _] -> {:ok, dir}
    end
  catch
    # The index is between an end and a start.
    :exit, _reason -> :none
  end

  # --- what the server says ---------------------------------------------------------

  # What came after the one that ended the connection is not read.
  defp heard(_text, %{socket: nil} = s), do: s
  defp heard(:upgraded, s), do: step(%{s | upgraded: true}, &CodexServerState.opened/1)

  defp heard(text, s) do
    case Jason.decode(text) do
      {:ok, %{} = message} -> step(s, &CodexServerState.heard(&1, message, s.now.()))
      _nothing_of_codexs -> fault(s, :not_readable)
    end
  end

  defp step(s, how) do
    {core, actions} = how.(s.core)
    run(%{s | core: core}, actions)
  end

  # Each can lead to more, which come after those that were asked for before.
  defp run(s, []), do: s

  defp run(%{socket: nil} = s, [action | rest])
       when is_tuple(action) and elem(action, 0) in @of_connection,
       do: run(s, rest)

  defp run(s, [action | rest]) do
    {s, more} = act(s, action)
    run(s, rest ++ more)
  end

  defp act(s, {:send, message}) do
    case CodexServerSocket.send_json(s.socket, message) do
      {:ok, socket} -> {%{s | socket: socket}, []}
      {:error, reason} -> {fault(s, reason), []}
    end
  end

  defp act(s, {:timer, name, ms}) do
    _timer = s.schedule.({:timer, s.ref, name}, ms)
    {s, []}
  end

  defp act(s, {:session, id}) do
    said = TerminalRequests.session("codex", id, s.opts)
    more(s, CodexServerState.session(s.core, id, said))
  end

  # The holder is watched before it is asked, so that its end is never missed.
  defp act(s, {:hold, key, ask}) do
    s = watched(s)
    more(s, CodexServerState.held(s.core, key, hold(s.watching, ask)))
  end

  # A holder that is gone took its cards with it, and the one after it ended them.
  defp act(%{watching: nil} = s, {what, _card}) when what in [:closing, :unconfirmed], do: {s, []}
  defp act(%{watching: nil} = s, {:ended, _card, _ending}), do: {s, []}

  # `:answered` is an answer that was taken here and lost to the terminal's. It comes as a
  # message that finds its card closing.
  defp act(%{watching: {holder, _ref}} = s, {:closing, card}) do
    _open_or_answered = TerminalRequests.closing(holder, card)
    {s, []}
  end

  defp act(%{watching: {holder, _ref}} = s, {:unconfirmed, card}) do
    :ok = TerminalRequests.unconfirmed(holder, card)
    {s, []}
  end

  defp act(%{watching: {holder, _ref}} = s, {:ended, card, ending}) do
    :ok = TerminalRequests.ended(holder, card, ending)
    {s, []}
  end

  defp act(s, {:point, point}) do
    :ok = Telemetry.terminal_request(point)
    {s, []}
  end

  defp act(s, {:log, what}) do
    :ok = logged(what)
    {s, []}
  end

  defp act(s, {:drop, reason}), do: {fault(s, reason), []}
  defp act(s, :ready), do: {%{s | stood: 0}, []}

  defp more(s, {core, actions}), do: {%{s | core: core}, actions}

  defp hold({holder, _ref}, ask), do: TerminalRequests.hold(holder, ask)
  defp hold(nil, _ask), do: {:error, :holder_unavailable}

  # The very process that has the cards: one that started since has none of them.
  defp watched(%{watching: nil} = s) do
    case GenServer.whereis(s.holder) do
      holder when is_pid(holder) -> %{s | watching: {holder, Process.monitor(holder)}}
      nil -> s
    end
  end

  defp watched(s), do: s

  # --- the connection ends ----------------------------------------------------------

  defp fault(s, reason), do: s |> spaced() |> closed(:connection_lost) |> troubled(reason)

  # The next look tries again after the first, and each one after that waits about twice as
  # long as the one before. A server that is not there is looked for at every look.
  defp spaced(%{stood: looks} = s) when is_integer(looks) do
    faults = min(s.faults + 1, @most_faults)
    %{s | faults: faults, wait: 2 ** (faults - 1) - 1}
  end

  defp spaced(s), do: s

  defp closed(%{socket: nil} = s, _reason), do: s

  defp closed(s, reason) do
    :ok = CodexServerSocket.close(s.socket)
    s = %{s | socket: nil, ref: nil, upgraded: false, stood: nil}
    step(s, &CodexServerState.closed(&1, reason, s.now.()))
  end

  defp troubled(%{trouble: nil} = s, reason) do
    :ok = lost(reason)
    %{s | trouble: reason}
  end

  defp troubled(s, _reason), do: s

  # The server outlives its terminals. It ends for a new version, or as the owner stops it.
  defp lost(:closed), do: Logger.info("Codex's server for the owner's terminals has ended")

  defp lost(reason) do
    Logger.warning(
      "What Codex asks in the owner's terminals cannot be shown in Code: #{inspect(reason)}; " <>
        "trying again by itself"
    )
  end

  defp recovered(%{trouble: nil} = s), do: s

  defp recovered(s) do
    Logger.info("What Codex asks in the owner's terminals can be shown in Code again")
    %{s | trouble: nil}
  end

  # --- logged -----------------------------------------------------------------------

  defp logged({:unshown, method}) do
    Logger.info(
      "Codex asks something in a terminal that has no card, and the terminal alone asks it: " <>
        inspect(method, printable_limit: 120)
    )
  end

  defp logged({:no_card, reason}) do
    Logger.info("A request of a Codex terminal session got no card: #{inspect(reason)}")
  end

  defp logged(:not_followed) do
    Logger.info("Codex's server let a session of the owner's not be followed; trying again")
  end

  defp logged({:unusable, kind}) do
    Logger.error(
      "An app's answer to a Codex terminal session has no words of Codex's, and was not " <>
        "given: #{kind}"
    )
  end

  defp logged(:refused) do
    Logger.warning("Codex did not take an app's answer to a question of a terminal session")
  end
end
