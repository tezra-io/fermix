defmodule FermixCore.Coding.Store.Recovery do
  @moduledoc """
  Check an interrupted writer's group without signalling a persisted OS
  identity. Only an absent group or a previously recorded reap releases
  the same reservation generation. This never changes the turn outcome.
  A group recorded under another boot of this computer is absent (its
  restart ended it, and its number may now name another), known without
  asking; while this boot cannot be read (`Coding.Executor.BootIdentity`), a group
  recorded under a boot stays fenced, as `{:boot_unverified, reason}`, and
  a pass starts one read of the boot (the store's `:read_boot`) in a process
  of its own, which the store monitors from its start and whose answer comes
  as a message (`boot_answered/3`): a read that hangs keeps no store call
  waiting. A readable answer checks the fences at once; an unreadable one, or
  a read that ends without one (`boot_lost/3`), waits for the next pass.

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

  alias FermixCore.Coding.Store.Admission

  @first_ms 1_000
  @cap_ms 60_000

  @type counts :: %{
          released: non_neg_integer(),
          held: non_neg_integer(),
          failed: %{optional({String.t(), String.t()}) => term()},
          left: [list()],
          freed: [String.t()]
        }

  @doc """
  The schedule a store starts with: no fence known, nothing armed. `freed`
  holds the sessions the last pass gave their next turn back
  (`Admission.retire/4`), until the store takes them to tell the apps.
  """
  @spec idle() :: map()
  def idle, do: %{rows: [], wait: nil, token: nil, timer: nil, failed: %{}, freed: []}

  @doc "The sessions the last pass freed, each handed over once."
  @spec take_freed(map()) :: {[String.t()], map()}
  def take_freed(%{fences: %{freed: freed} = fences} = state),
    do: {freed, %{state | fences: %{fences | freed: []}}}

  @doc """
  The answer of the boot read `tag` names, as its process sent it. A
  readable boot checks the fences at once when any is left; an answer for
  a read the store no longer waits on is dropped.
  """
  @spec boot_answered(map(), reference(), {:ok, String.t()} | {:error, term()}) :: map()
  def boot_answered(%{reading_boot: {tag, monitor}} = state, tag, boot) do
    Process.demonitor(monitor, [:flush])
    checked(%{state | boot: boot, reading_boot: nil})
  end

  def boot_answered(state, _stale, _boot), do: state

  @doc "The boot read `monitor` watches ended without an answer: the next pass reads again."
  @spec boot_lost(map(), reference(), term()) :: map()
  def boot_lost(%{reading_boot: {_tag, monitor}} = state, monitor, reason) do
    Logger.warning(
      "coding: reading this boot's identity ended without an answer (#{inspect(reason)}); " <>
        "the next fence check reads it again"
    )

    %{state | boot: {:error, {:boot_read_lost, reason}}, reading_boot: nil}
  end

  defp checked(%{status: :open, boot: {:ok, _}, fences: %{rows: [_ | _]}} = state) do
    {_counts, next} = pass(state)
    next
  end

  defp checked(state), do: state

  @doc """
  Checks every fenced or releasing writer (a writer is fenced only once its
  turn has settled), in the store's own process, schedules the next check
  while a fence is left, and starts reading this boot again while it is
  unread (`boot_answered/3`).
  """
  @spec pass(map()) :: {{:ok, counts()} | {:error, term()}, map()}
  def pass(%{status: :open} = state) do
    %{conn: conn, group_check: check, boot: boot} = state
    result = reconcile(&Admission.execute(conn, &1), check, boot)
    {result, state |> scheduled(result) |> freeing(result) |> boot_read()}
  end

  defp freeing(%{fences: fences} = state, {:ok, %{freed: freed}}),
    do: %{state | fences: %{fences | freed: freed}}

  defp freeing(state, {:error, _unread}), do: state

  # This boot, read again while it could not be read: a host command or a
  # file, bounded by the reader, in a process the store monitors from its
  # start, one read at a time. Its answer is tagged so a late one is known.
  defp boot_read(%{boot: {:error, _unread}, reading_boot: nil, read_boot: read_boot} = state) do
    store = self()
    tag = make_ref()
    {_pid, monitor} = spawn_monitor(fn -> send(store, {:boot_read, tag, read_boot.()}) end)
    %{state | reading_boot: {tag, monitor}}
  end

  defp boot_read(state), do: state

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
      counts = %{released: 0, held: 0, failed: %{}, left: [], freed: []}
      {:ok, Enum.reduce(rows, counts, &recover(&1, &2, execute, {check, boot}))}
    end
  end

  # One row's failure is that row's: it is reported and the rest go on.
  defp recover([holder, generation | _] = row, counts, execute, probes) do
    case proof(row, execute, probes) do
      {:ok, :freed} ->
        %{counts | released: counts.released + 1, freed: [holder | counts.freed]}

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
