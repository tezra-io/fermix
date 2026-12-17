defmodule FermixCore.Coding.Recovery do
  @moduledoc """
  Check an interrupted writer's group without signalling a persisted OS
  identity. Only an absent group or a previously recorded reap releases
  the same reservation generation. This never changes the turn outcome.
  """
  alias FermixCore.Coding.Admission
  alias FermixCore.Coding.NativeEvidence
  alias FermixCore.Harness.MachineStore

  @spec notify(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def notify(s, t, %{"notify_when_finished" => on, "expected_rev" => rev})
      when is_map(s) and is_map(t) do
    with true <- rev == t.revision,
         {:ok, turn} <- selected(t, on, Keyword.get(s.opts, :vendor_opts, [])),
         true <- s.authorized?.() do
      op(s.store, {:notify, s, t, turn})
    else
      false when rev != t.revision -> {:error, {:stale_revision, t.revision}}
      false -> {:error, :not_authorized}
      {:error, reason} -> {:error, reason}
    end
  end

  defp selected(_, false, _), do: {:ok, nil}

  defp selected(t, true, opts) do
    with true <- t.holder in ["external", "unknown"],
         true <- t.source in ["cli", "vscode", "ide", "appServer", "exec"],
         {:ok, %{outcome: :running, native_turn: id}} <- NativeEvidence.read(t, nil, opts) do
      {:ok, id}
    else
      _ -> {:error, :no_live_external_turn}
    end
  end

  @spec refresh(map(), GenServer.server()) :: {:ok, non_neg_integer()} | {:error, term()}
  def refresh(%{dir: path} = s, store) when is_binary(path) do
    with {:ok, rows} <- op(store, {:pending, s}) do
      Enum.reduce_while(rows, {:ok, 0}, &refresh_one(&1, &2, s, store))
    end
  end

  defp refresh_one(row, {:ok, total}, s, store) do
    when_seen = row.native_turn || row.notify_turn

    outcome =
      case NativeEvidence.read(row, when_seen, dir: s.dir) do
        {:ok, %{native_turn: ^when_seen, outcome: status}} when is_binary(status) -> status
        _ -> nil
      end

    case op(store, {:observed, s, row, outcome}) do
      {:ok, n} -> {:cont, {:ok, total + n}}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp op(store, op), do: MachineStore.operation({:catalog, {:outcomes, op}}, server: store)

  @spec writers(GenServer.server(), function()) :: {:ok, map()} | {:error, term()}
  def writers(store, check \\ &FermixNif.check_pgid/1) when is_function(check, 1) do
    reconcile(fn op -> MachineStore.operation(op, server: store) end, check)
  end

  @doc "Called in the writer's boot continuation before opening admission."
  @spec boot(term()) :: {:ok, map()} | {:error, term()}
  def boot(conn), do: reconcile(&Admission.execute(conn, &1), &FermixNif.check_pgid/1)

  defp reconcile(execute, check) do
    with {:ok, rows} <- execute.(:fences) do
      Enum.reduce_while(rows, {:ok, %{released: 0, held: 0}}, &recover(&1, &2, execute, check))
    end
  end

  defp recover(row, {:ok, counts}, execute, check) do
    case proof(row, execute, check) do
      {:ok, :released} -> {:cont, {:ok, %{counts | released: counts.released + 1}}}
      :present -> {:cont, {:ok, %{counts | held: counts.held + 1}}}
      {:error, :stale_generation} -> {:cont, {:ok, counts}}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp proof([holder, gen, nil, nil], execute, _) do
    execute.({:release, holder, gen})
  end

  defp proof([holder, gen, worker, pgid], execute, check)
       when is_binary(worker) and pgid in 2..2_147_483_647 do
    case check.(pgid) do
      {:error, :esrch} ->
        execute.({:reaped, holder, gen, worker, pgid})

      :ok ->
        :present

      {:error, :eperm} ->
        :present

      {:error, reason} ->
        {:error, {:group_unverified, reason}}
    end
  end

  defp proof(_, _, _), do: {:error, :invalid_group}
end
