defmodule FermixCore.Coding.Executor.NativeOutcomes do
  @moduledoc """
  The executor's half of watching a native turn it did not start: pin a
  watch to the live external turn a person asked to hear about, and read
  each pending watch's outcome from native history. The watches
  themselves are `Coding.Store.NativeOutcomes`, reached through
  `Harness.MachineStore`.
  """
  alias FermixCore.Coding.Executor.NativeEvidence
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Store.Pages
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

  # Only another app working in the session runs a turn to follow: one that
  # holds it at its prompt runs none, whatever its transcript's last turn
  # looks like (`Store.Pages.hold/1`).
  defp selected(t, true, opts) do
    with true <- t.holder == "unknown" or Pages.hold(t) == :external_writer,
         true <- Harnesses.followed?(t.agent, t.source),
         {:ok, %{outcome: :running, native_turn: id}} <- NativeEvidence.read(t, nil, opts) do
      {:ok, id}
    else
      _ -> {:error, :no_live_external_turn}
    end
  end

  @doc """
  Asks the harness of `s` how each of its turns ended that Fermix waits to hear of, and
  records those that did. `opts` are the ones its caller looks at the harness with.
  """
  @spec refresh(map(), GenServer.server(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def refresh(%{dir: path} = s, store, opts \\ []) when is_binary(path) and is_list(opts) do
    opts = Keyword.put(opts, :dir, path)

    with {:ok, rows} <- op(store, {:pending, s}) do
      Enum.reduce_while(rows, {:ok, 0}, &refresh_one(&1, &2, s, store, opts))
    end
  end

  defp refresh_one(row, {:ok, total}, s, store, opts) do
    when_seen = row.native_turn || row.notify_turn

    outcome =
      case NativeEvidence.read(row, when_seen, opts) do
        {:ok, %{native_turn: ^when_seen, outcome: status}} when is_binary(status) -> status
        _ -> nil
      end

    case op(store, {:observed, s, row, outcome}) do
      {:ok, n} -> {:cont, {:ok, total + n}}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp op(store, op), do: MachineStore.operation({:catalog, {:outcomes, op}}, server: store)
end
