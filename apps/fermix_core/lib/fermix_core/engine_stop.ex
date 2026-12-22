defmodule FermixCore.EngineStop do
  @moduledoc """
  What an orderly stop of the engine (a restart, an upgrade, a move, the
  management lifecycle's stop, the service manager's SIGTERM) ends while
  every tree still runs: the phone call in progress, and every coding turn
  and loaded coding session.

  Applications stop in reverse start order, and the web and channels
  applications start after the core they need, so they stop before it, and
  the channels application's tree, a call's backend, with them. So the web
  application's `prep_stop/1`, the channels application's and the core's each
  call `prepare/1`: whichever runs first does the work, and the later ones
  neither ask nor wait again, for what has not ended by the bound either, so
  the whole stop waits once. The core's own is the one that counts when it runs
  alone. Once the trees go down it is too late: the coding worker ends
  before the turns that wait for its word, and a turn that never settled
  comes back `unknown`.

  The call (`PhoneCalls.Manager.drain_for_stop/0`) and the coding sessions
  end side by side, both inside `PhoneCalls.Limits.shutdown_drain_ms/0`,
  which leaves the trees the rest of the smallest window the engine gets to
  stop in. The machine's store first refuses new coding work for good
  (`:engine_stopping`), so nothing starts that the stop would cut off. Each
  turn is then stopped as the owner's Stop stops it, and says the engine
  ended it. Nothing is forced at the bound: a turn still running is left as
  the next boot settles it, which is also all that a crash or a kill of the
  engine leaves.
  """
  require Logger

  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Harness.MachineStore
  alias FermixCore.PhoneCalls.Limits
  alias FermixCore.PhoneCalls.Manager, as: PhoneCallsManager

  @doc """
  Ends the call in progress and the coding sessions, and returns once both
  have ended or the bound is reached. Options, for tests: `:registry` and
  `:store` name the coding registry and store, `:wait_ms` is the bound on the
  coding sessions and `:end_call` ends the call.
  """
  @spec prepare(keyword()) :: :ok
  def prepare(opts \\ []) when is_list(opts) do
    bound = make_ref()
    wait_ms = Keyword.get(opts, :wait_ms, Limits.shutdown_drain_ms())
    timer = Process.send_after(self(), {bound, :reached}, wait_ms)
    sessions = stop_sessions(opts)
    _call = Keyword.get(opts, :end_call, &PhoneCallsManager.drain_for_stop/0).()
    left = ended(sessions, bound)
    :ok = let_go(timer, bound)
    said(length(sessions), left)
  end

  defp stop_sessions(opts) do
    registry = Keyword.get(opts, :registry, FermixCore.Coding.Registry)

    if Process.whereis(registry) && not Live.stopping?(registry) do
      :ok = refuse_new(Keyword.get(opts, :store, MachineStore))
      for pid <- Live.engine_stopping(registry), do: Process.monitor(pid)
    else
      []
    end
  end

  # A store that cannot answer admits nothing either, or is asked in vain:
  # the turns are stopped all the same.
  defp refuse_new(store) do
    case MachineStore.operation(:engine_stopping, server: store) do
      {:ok, :held} ->
        :ok

      {:error, reason} ->
        Logger.warning("engine stop: new coding work could not be refused (#{inspect(reason)})")
    end
  end

  # A bound reached unread leaves no message behind.
  defp let_go(timer, bound) do
    _remaining = Process.cancel_timer(timer)

    receive do
      {^bound, :reached} -> :ok
    after
      0 -> :ok
    end
  end

  # How many sessions have not ended by the bound.
  defp ended([], _bound), do: 0

  defp ended([session | rest] = left, bound) do
    receive do
      {:DOWN, ^session, :process, _pid, _reason} -> ended(rest, bound)
      {^bound, :reached} -> Enum.count(left, &running?/1)
    end
  end

  defp running?(session) do
    receive do
      {:DOWN, ^session, :process, _pid, _reason} -> false
    after
      0 -> Process.demonitor(session, [:flush])
    end
  end

  defp said(0, 0), do: :ok

  defp said(count, 0),
    do: Logger.info("engine stop: the coding sessions ended before the stop (#{count})")

  defp said(count, left),
    do:
      Logger.warning(
        "engine stop: #{left} of #{count} coding sessions had not ended; the next start settles them"
      )
end
