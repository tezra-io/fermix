defmodule FermixCore.Coding.Home.Alert do
  @moduledoc """
  One leased delivery. Recheck the grant, live decision and exact unread
  revision. The only fields offered to a push transport are the route
  binding, opaque reference, revision and attempt count.
  """
  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Sync
  alias FermixCore.Coding.Home.Service
  alias FermixCore.Coding.Telemetry
  alias FermixCore.Memory.Repo

  @spec subscribe(map()) :: :ok | {:error, term()}
  def subscribe(%{pairing: nil}), do: :ok

  def subscribe(%{pairing: pairing} = s) when is_binary(pairing) do
    with {:ok, _} <- Registry.register(registry(s.opts), topic(s), s.client), do: :ok
  end

  @spec deliver(map(), keyword()) :: :ok | :stale | {:error, term()}
  def deliver(%{lease: lease} = d, opts) when is_binary(lease) and is_list(opts) do
    with {:ok, s} <- Service.resume(d, opts, :home),
         {:ok, :current} <- db(opts, {:verify, d, clock(opts)}) do
      check(s, d, opts)
    else
      {:error, why} when why in [:stale_delivery, :continue_required, :not_authorized] ->
        :stale

      {:error, why}
      when why in [:wrong_executor, :stale_binding, :link_denied, :disabled, :stale_epoch] ->
        finish(d, :revoked, opts)

      {:error, _reason} ->
        finish(d, :deferred, opts)
    end
  end

  defp check(s, d, opts) do
    case Sync.actionable(s, d) do
      {:ok, true} -> offer(d, opts)
      {:ok, false} -> withdraw(s, d)
      {:error, _reason} -> finish(d, :deferred, opts)
    end
  end

  defp withdraw(s, d) do
    with {:ok, :withdrawn} <- db(s.opts, {:withdraw_exact, s, d}),
         :ok <- Activity.committed(s),
         do: :stale
  end

  defp offer(d, opts) do
    entries = Registry.lookup(registry(opts), topic(d))

    if is_nil(d.live_at) and d.attempts == 0 and entries != [] do
      publish(d, opts, entries)
    else
      offline(d, opts)
    end
  end

  defp publish(d, opts, entries) do
    with {:ok, :current} <- db(opts, {:verify, d, clock(opts)}) do
      event = {:coding_notice, Map.take(d, [:notice_id, :executor_id, :revision])}
      for {pid, client} <- entries, client == d.client, do: send(pid, event)
      finish(d, :live, opts)
    else
      {:error, :stale_delivery} -> :stale
      {:error, reason} -> {:error, reason}
    end
  end

  defp offline(%{client: :desktop} = d, opts), do: finish(d, :offline, opts)

  defp offline(%{client: :phone} = d, opts) do
    push = Keyword.fetch!(opts, :push)

    case db(opts, {:attempt, d, clock(opts)}) do
      {:ok, claimed} ->
        :ok = Telemetry.notice(claimed, :attempt)
        safe = Map.take(claimed, [:device, :pairing, :notice_id, :revision, :attempts])
        finish(claimed, push.(safe), opts)

      {:error, :stale_delivery} ->
        :stale

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp finish(d, result, opts) do
    case db(opts, {:finish, d, result, clock(opts)}) do
      {:ok, :recorded} -> Telemetry.notice(d, phase(result))
      {:error, :stale_delivery} -> :stale
      {:error, reason} -> {:error, reason}
    end
  end

  defp phase({:retry, _}), do: :retry
  defp phase(result) when is_atom(result), do: result

  defp registry(opts), do: Keyword.get(opts, :registry, FermixCore.Coding.Registry)
  defp topic(s), do: {:notice, s.home, s.owner, s.device, s.pairing}
  defp db(opts, op), do: Repo.coding({:delivery, op}, server: Keyword.get(opts, :repo, Repo))
  defp clock(opts), do: Keyword.get(opts, :clock, fn -> System.system_time(:millisecond) end).()
end
