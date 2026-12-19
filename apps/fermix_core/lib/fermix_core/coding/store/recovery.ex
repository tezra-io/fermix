defmodule FermixCore.Coding.Store.Recovery do
  @moduledoc """
  Check an interrupted writer's group without signalling a persisted OS
  identity. Only an absent group or a previously recorded reap releases
  the same reservation generation. This never changes the turn outcome.
  A group recorded under another boot of this computer is absent (its
  restart ended it, and its number may now name another), known without
  asking; while this boot cannot be read (`Coding.Executor.BootIdentity`), a group
  recorded under a boot stays fenced, as `{:boot_unverified, reason}`.

  The fence check runs only inside `Harness.MachineStore`, on one schedule
  the store keeps in its state under `:fences`: at boot, on
  `coding_check`/`coding_refresh` (`:recheck_fences`), soon after a worker
  is lost (`MachineStore.recheck/1`), soon after a commit leaves a fence
  that was not there before, and again while any fence is left, the wait
  doubling from 1 s to a cap of 60 s, where it stays until the last fence
  is released. Each fence is checked on its own: one whose
  group cannot be checked is logged once when that starts and once when it
  ends, stays fenced, and never stops the others.
  """
  require Logger

  alias FermixCore.Coding.Executor.NativeEvidence
  alias FermixCore.Coding.Store.Admission
  alias FermixCore.Harness.MachineStore

  @first_ms 1_000
  @cap_ms 60_000

  @type counts :: %{
          released: non_neg_integer(),
          held: non_neg_integer(),
          failed: %{optional({String.t(), String.t()}) => term()},
          left: [list()]
        }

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

  @doc "The schedule a store starts with: no fence known, nothing armed."
  @spec idle() :: map()
  def idle, do: %{rows: [], wait: nil, token: nil, timer: nil, failed: %{}}

  @doc """
  Checks every fenced writer whose turn has settled, in the store's own
  process, and schedules the next check while a fence is left.
  """
  @spec pass(map()) :: {{:ok, counts()} | {:error, term()}, map()}
  def pass(%{status: :open, conn: conn, group_check: check, boot: boot} = state) do
    result = reconcile(&Admission.execute(conn, &1), check, boot)
    {result, scheduled(state, result)}
  end

  @doc """
  After each store commit: a fence that was not there before starts the
  schedule at its first wait, and none left ends it.
  """
  @spec watch(map()) :: map()
  def watch(%{status: :open} = state), do: listed(state, &(&1 -- state.fences.rows != []))
  def watch(state), do: state

  @doc "A worker was lost: check the fences at the first wait."
  @spec soon(map()) :: map()
  def soon(%{status: :open} = state), do: listed(state, fn _rows -> true end)
  def soon(state), do: state

  @doc "The scheduled check, when `token` is still the armed one."
  @spec due(map(), reference()) :: map()
  def due(%{status: :open, fences: %{token: token}} = state, token) do
    {_counts, next} = pass(state)
    next
  end

  def due(state, _stale), do: state

  # A list that cannot be read is armed anyway: the pass reads it again
  # and reports a failure that lasts.
  defp listed(state, restart?) do
    case Admission.execute(state.conn, :fences) do
      {:ok, []} -> ended(state)
      {:ok, rows} -> if restart?.(rows), do: arm(state, rows, @first_ms), else: state
      {:error, _unread} -> arm(state, state.fences.rows, @first_ms)
    end
  end

  defp scheduled(state, {:ok, %{left: [], failed: failed}}),
    do: state |> reported(failed) |> ended()

  defp scheduled(state, {:ok, %{left: left, failed: failed}}),
    do: state |> reported(failed) |> arm(left, later(state.fences))

  # The list itself could not be read: what was known about each fence stands.
  defp scheduled(%{fences: fences} = state, {:error, reason}) do
    state
    |> reported(Map.put(fences.failed, :fences, reason))
    |> arm(fences.rows, later(fences))
  end

  defp arm(%{fences: fences} = state, rows, wait) do
    cancel(fences)
    token = make_ref()
    timer = if state.timer_enabled, do: Process.send_after(self(), {:recheck_fences, token}, wait)
    %{state | fences: %{fences | rows: rows, wait: wait, token: token, timer: timer}}
  end

  defp ended(state) do
    %{fences: fences} = reported(state, %{})
    cancel(fences)
    %{state | fences: idle()}
  end

  defp cancel(%{timer: nil}), do: :ok
  defp cancel(%{timer: timer}), do: _left = Process.cancel_timer(timer)

  defp later(%{wait: nil}), do: @first_ms
  defp later(%{wait: wait}), do: min(wait * 2, @cap_ms)

  # Logged once when a fence cannot be checked and once when it can again.
  defp reported(%{fences: fences} = state, failed) do
    for {key, reason} <- failed, not Map.has_key?(fences.failed, key) do
      Logger.warning(
        "coding: #{named(key)} could not be checked (#{inspect(reason)}); " <>
          "its folder stays locked and is checked again"
      )
    end

    for {key, _} <- fences.failed,
        not Map.has_key?(failed, key),
        do: Logger.info("coding: #{named(key)} could be checked again")

    %{state | fences: %{fences | failed: failed}}
  end

  defp named(:fences), do: "the list of fenced writers"
  defp named({holder, generation}), do: "the writer of #{holder} (#{generation})"

  defp reconcile(execute, check, boot) do
    with {:ok, rows} <- execute.(:fences) do
      counts = %{released: 0, held: 0, failed: %{}, left: []}
      {:ok, Enum.reduce(rows, counts, &recover(&1, &2, execute, {check, boot}))}
    end
  end

  # One row's failure is that row's: it is reported and the rest go on.
  defp recover([holder, generation | _] = row, counts, execute, probes) do
    case proof(row, execute, probes) do
      {:ok, :released} ->
        %{counts | released: counts.released + 1}

      :present ->
        %{counts | held: counts.held + 1, left: [row | counts.left]}

      {:error, :stale_generation} ->
        counts

      {:error, reason} ->
        failed = Map.put(counts.failed, {holder, generation}, reason)
        %{counts | failed: failed, left: [row | counts.left]}
    end
  end

  defp proof([holder, gen, nil, nil, _boot], execute, _) do
    execute.({:release, holder, gen})
  end

  defp proof([holder, gen, worker, pgid, recorded] = row, execute, {check, boot})
       when is_binary(worker) and pgid in 2..2_147_483_647 do
    case booted(recorded, boot) do
      :same -> group(row, execute, check)
      :restarted -> execute.({:reaped, holder, gen, worker, pgid})
      {:error, reason} -> {:error, {:boot_unverified, reason}}
    end
  end

  defp proof(_, _, _), do: {:error, :invalid_group}

  # A group recorded under another boot of this computer was ended by its
  # restart. One recorded under no boot (this boot was unreadable when it
  # started) is asked about by its number; one recorded under a boot, while
  # this boot cannot be read, cannot be told apart and stays fenced.
  defp booted(nil, _boot), do: :same
  defp booted(recorded, {:ok, recorded}), do: :same
  defp booted(_recorded, {:ok, _other}), do: :restarted
  defp booted(_recorded, {:error, reason}), do: {:error, reason}

  defp group([holder, gen, worker, pgid, _boot], execute, check) do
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
end
