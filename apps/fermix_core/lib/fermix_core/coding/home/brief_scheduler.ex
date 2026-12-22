defmodule FermixCore.Coding.Home.BriefScheduler do
  @moduledoc """
  Primary-only. One supervised batch at a time, with no timer or model
  traffic while sharing is off. Settings changes cancel outstanding work
  and erase the old permission before another sweep may start.
  """
  use GenServer
  require Logger
  alias FermixCore.Coding.Home.BriefBatch
  alias FermixCore.Coding.Home.Briefs
  alias FermixCore.Memory.Repo

  @interval :timer.minutes(5)

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @spec changed(boolean(), GenServer.server()) :: :ok
  def changed(enabled, server \\ __MODULE__) when is_boolean(enabled),
    do: GenServer.cast(server, {:sharing, enabled})

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    registry = Keyword.get(opts, :registry, FermixCore.Coding.Registry)

    if is_atom(registry) and Process.whereis(registry) != nil do
      {:ok, _} = Registry.register(registry, :code_follow, nil)
    end

    s = %{opts: opts, job: nil, timer: nil, enabled: Briefs.enabled?(opts), retry: false}
    {:ok, s, {:continue, :boot}}
  end

  @impl true
  def handle_continue(:boot, %{enabled: true} = s), do: {:noreply, start(s)}
  def handle_continue(:boot, s), do: {:noreply, erase(s)}

  @impl true
  def handle_cast({:sharing, false}, s), do: {:noreply, erase(%{s | enabled: false})}

  def handle_cast({:sharing, true}, %{enabled: false, job: nil} = s),
    do: {:noreply, start(%{s | enabled: true})}

  def handle_cast({:sharing, true}, s), do: {:noreply, %{s | enabled: true}}

  @impl true
  # Link and permission changes can race the previous delivery. Coalesce
  # them so that a reconnect during a failed attempt is not lost.
  def handle_info(:reconcile, %{enabled: false, job: nil} = s), do: {:noreply, erase(s)}
  def handle_info(:reconcile, %{enabled: false} = s), do: {:noreply, %{s | retry: true}}

  def handle_info(:sweep, %{enabled: true, job: nil} = s),
    do: {:noreply, start(%{s | timer: nil})}

  def handle_info({ref, result}, %{job: %{ref: ref}} = s) do
    Process.demonitor(ref, [:flush])
    report(result)
    {:noreply, arm(%{s | job: nil})}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{job: %{ref: ref}} = s) do
    Logger.warning("Code brief sweep stopped before completion")
    {:noreply, arm(%{s | job: nil})}
  end

  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def terminate(_, s), do: cancel(s)

  defp arm(%{enabled: false, retry: true} = s), do: erase(s)
  defp arm(%{enabled: true} = s), do: %{s | timer: Process.send_after(self(), :sweep, @interval)}
  defp arm(s), do: s

  defp start(s) do
    run = Keyword.get(s.opts, :run, &BriefBatch.run/1)

    job =
      Task.async(fn ->
        Process.flag(:sensitive, true)
        run.(s.opts)
      end)

    %{s | job: job}
  end

  defp erase(s) do
    cancel(s)
    repo = Keyword.get(s.opts, :repo, Repo)
    s = %{s | timer: nil, job: nil, retry: false}

    case Repo.coding(:present?, server: repo) do
      {:ok, true} ->
        revoke(s, s.opts)

      {:ok, false} ->
        s

      {:error, _reason} ->
        Logger.warning("Project summary consent could not be checked")
        s
    end
  end

  defp revoke(s, opts) do
    with {:ok, _} <- Briefs.home(opts, :revoke),
         {:ok, work} <- Briefs.home(opts, :work) do
      if work == [], do: s, else: %{s | job: Task.async(fn -> BriefBatch.withdrawals(opts) end)}
    else
      {:error, _reason} ->
        Logger.error("Could not invalidate Code project grants")
        s
    end
  end

  defp cancel(s) do
    if s.timer, do: Process.cancel_timer(s.timer)
    if s.job, do: Task.shutdown(s.job, :brutal_kill)
    :ok
  end

  defp report({:ok, %{errors: 0}}), do: :ok

  defp report({:ok, %{reasons: reasons}}) when is_map(reasons),
    do: Logger.warning("Code brief coverage is incomplete (#{inspect(reasons)})")

  defp report(_), do: Logger.warning("Code brief coverage is incomplete")
end
