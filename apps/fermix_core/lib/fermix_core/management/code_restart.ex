defmodule FermixCore.Management.CodeRestart do
  @moduledoc """
  Manual and automatic restart admission. A short management lease holds
  new launches. Only Commit may interrupt an existing writer: it marks the
  writers as stopping, and the engine's stop that follows it ends them
  (`FermixCore.EngineStop`), as every orderly stop does. An owner deferral
  instead waits for the writer transaction with no lease timer.
  """
  require Logger
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Management.Lifecycle
  alias FermixCore.Management.PhoneCalls

  @spec new(keyword()) :: map()
  def new(opts) when is_list(opts) do
    %{
      store: opts[:coding_store],
      pending: nil,
      phone_check: Keyword.get(opts, :phone_check, &PhoneCalls.check_restart/0),
      can_restart?: opts[:can_restart?],
      restart: Keyword.get(opts, :restart, &Lifecycle.restart_self/0)
    }
  end

  @doc """
  Why a restart is refused while `count` coding sessions work here, for a
  client that takes no Code decision (`fermix restart`, an app from before Code).
  """
  @spec working_sentence(pos_integer()) :: String.t()
  def working_sentence(1) do
    "A coding session is still working, and restarting Fermix now would stop it. " <>
      "Let it finish, or stop it, then restart."
  end

  def working_sentence(count) when is_integer(count) and count > 1 do
    "#{count} coding sessions are still working, and restarting Fermix now would stop them. " <>
      "Let them finish, or stop them, then restart."
  end

  @doc "A server restart takes the same admission hold as a committed idle restart."
  @spec when_idle(GenServer.server(), (-> :ok | {:error, term()})) :: :ok | {:error, term()}
  def when_idle(store, restart) when not is_nil(store) and is_function(restart, 0) do
    c = new(coding_store: store)

    with {:lease, held} <- prepare(c, :ordinary) do
      case restart.() do
        :ok ->
          :ok

        error ->
          release(c, held)
          error
      end
    end
  end

  @spec prepare(map(), :ordinary | :preview | {atom(), String.t()}) ::
          {:lease, term()}
          | {:ok, map(), map()}
          | {:error, :busy | {:coding_working, pos_integer()}}
  def prepare(%{store: nil}, mode) when mode in [:ordinary, :preview], do: {:lease, nil}

  def prepare(%{pending: %{revision: rev} = p} = c, {:cancel, rev}) do
    with :ok <- cancel(c, p), do: {:ok, %{"status" => "cancelled"}, clear(c)}
  end

  def prepare(%{pending: %{} = p} = c, :preview), do: {:ok, deferred(p), c}

  def prepare(%{pending: nil, store: store} = c, mode) when not is_nil(store) do
    with pid when is_pid(pid) <- GenServer.whereis(store),
         {:ok, view} <- MachineStore.operation(:restart_snapshot, server: pid) do
      decide(c, mode, Map.put(view, :store, pid))
    else
      nil -> unavailable(:not_running)
      {:error, reason} -> unavailable(reason)
    end
  end

  def prepare(_, _), do: {:error, :busy}

  defp decide(c, mode, %{count: 0} = view) when mode in [:ordinary, :preview],
    do: hold(c, view, false)

  defp decide(_c, :ordinary, %{count: working}), do: {:error, {:coding_working, working}}

  defp decide(c, :preview, view) do
    choices = if can_restart?(c), do: ["defer", "now", "cancel"], else: ["now", "cancel"]

    {:ok, Map.merge(summary(view), %{"status" => "confirmation_required", "choices" => choices}),
     c}
  end

  defp decide(c, {:cancel, r}, %{revision: r}), do: {:ok, %{"status" => "cancelled"}, c}
  defp decide(c, {:now, r}, %{revision: r, count: n} = view) when n > 0, do: hold(c, view, true)

  defp decide(c, {:defer, r}, %{revision: r, count: n} = view) when n > 0 do
    if can_restart?(c) do
      monitor = Process.monitor(view.store)

      case reserve(view, :defer, r) do
        :ok ->
          {:ok, deferred(view), %{c | pending: Map.put(view, :monitor, monitor)}}

        error ->
          Process.demonitor(monitor, [:flush])
          error
      end
    else
      {:error, :busy}
    end
  end

  defp decide(_, _, _), do: {:error, :busy}

  defp summary(v),
    do: %{"revision" => v.revision, "count" => v.count, "waiting" => v.waiting, "runs" => v.runs}

  defp deferred(v), do: Map.put(summary(v), "status", "deferred")
  defp can_restart?(%{can_restart?: nil}), do: Lifecycle.restarts_itself?()
  defp can_restart?(c), do: c.can_restart?

  defp hold(_c, v, interrupt?) do
    with :ok <- reserve(v, :hold, v.revision),
         do: {:lease, %{revision: v.revision, interrupt?: interrupt?, store: v.store}}
  end

  @spec commit(map(), map() | nil) :: :ok | {:error, :busy}
  def commit(_c, nil), do: :ok

  def commit(_c, %{interrupt?: true, revision: rev} = held), do: reserve(held, :now, rev)
  def commit(_c, %{revision: rev} = held), do: reserve(held, :hold, rev)

  @spec cancel(map(), map() | nil) :: :ok | {:error, :busy}
  def cancel(_, nil), do: :ok
  def cancel(_c, %{revision: rev} = held), do: reserve(held, :cancel, rev)

  @spec clear(map()) :: map()
  def clear(%{pending: nil} = c), do: c

  def clear(%{pending: %{monitor: ref}} = c) do
    Process.demonitor(ref, [:flush])
    %{c | pending: nil}
  end

  @spec drained(map(), String.t()) :: map()
  def drained(%{pending: %{revision: rev}} = c, rev) do
    with true <- Process.alive?(c.pending.store) and can_restart?(c),
         :ok <- c.phone_check.(),
         :ok <- c.restart.() do
      clear(c)
    else
      _ ->
        Logger.warning("The deferred coding restart is no longer safe")
        release(c, c.pending)
        clear(c)
    end
  end

  def drained(c, _stale), do: c

  @spec release(map(), map() | nil) :: :ok
  def release(c, held) when is_map(c) do
    case cancel(c, held) do
      :ok -> :ok
      {:error, :busy} -> Logger.warning("The coding restart hold could not be released")
    end
  end

  # Changed writers and another hold are the race `busy` names. A ledger
  # fault is logged as one: the management contract answers `busy` for both.
  defp reserve(c, action, rev) do
    case MachineStore.operation({:restart, action, rev, self()}, server: c.store) do
      {:ok, _} -> :ok
      {:error, reason} when reason in [:writers_changed, :restart_pending] -> {:error, :busy}
      {:error, reason} -> unavailable(reason)
    end
  end

  defp unavailable(reason) do
    Logger.warning(
      "Restart held because the coding ledger could not be checked: #{inspect(reason)}"
    )

    {:error, :busy}
  end
end
