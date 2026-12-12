defmodule FermixCore.PhoneCalls.DeliveryWorker do
  @moduledoc """
  Permanent GenServer owning every report attempt after a call's hand-off
  (M94 §09, §10), mirroring `Harness.DeliveryWorker` narrowly.

  Every tick (`Limits.delivery_tick_ms/0`, self-rearming, never sooner than
  `Limits.delivery_min_rearm_ms/0`) it reads up to
  `Limits.max_reports_per_tick/0` terminal rows whose report is pending and
  due (`Ledger.pending_reports/3`: a backoff, or the Manager's hand-off lease,
  keeps a row out until it ends), makes ONE bounded send each
  (`PhoneCalls.Delivery.deliver/3`) and records the result on the row:

    * sent → `written`;
    * failed → `delivery_attempts + 1`, an exponential backoff (base 30 s, cap
      30 min, `backoff_ms/1`) and the error's words;
    * the failure that reaches `Limits.max_report_delivery_attempts/0` (the
      hand-off's attempt is the first, counted by the terminal write that
      leased it) → `delivery_unconfirmed`, the row's visible end state;
      nothing sends it again.

  **A mark the store refuses or does not answer is held here** (`held`, by
  call id) and written again on every tick that still reads its row, until
  it lands. Meanwhile the row is the row as that mark left it: a report that
  was sent, or is out of attempts, is not sent again; one whose send failed
  waits out its backoff and then makes its next attempt, counted from the
  held mark, so every copy after the first says it is sent again and the
  attempts end at the limit whatever the store answers. A held mark is
  logged once when it is first refused and once when it lands. A row that a
  tick's read, not cut at `Limits.max_reports_per_tick/0`, no longer lists as
  pending and due was settled by a write that landed after all, so its held
  mark is dropped; a full read may have left a due row out, and drops none.
  So after a read that came back whole, a mark is held only for a report the
  store still has pending. The marks live in this process: one that starts
  again holds none and counts from the row, so a report whose marks are
  still refused then is sent again after each start, saying it is a repeat.

  It only ever sends text: a report is never retried by dialing again. It
  serves no calls, so its bounded sends may block its own ticks. Draining is
  unconditional: turning phone calls off strands no report.

  A home with durable memory off has no ledger to drain: that is decided once,
  as the worker starts (the Repo's own answer, which holds for the life of
  this subtree), and no tick is ever armed; it is said once. A tick whose
  read fails is logged once when ticks start failing and once when they work
  again (the "Cascade roots" rule), never on every tick.
  """

  use GenServer

  require Logger

  alias FermixCore.Memory.Repo
  alias FermixCore.PhoneCalls.Call.Printable
  alias FermixCore.PhoneCalls.Delivery
  alias FermixCore.PhoneCalls.Ledger
  alias FermixCore.PhoneCalls.Limits
  alias FermixCore.Timeouts

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  The wait before attempt `attempts + 1`: `Limits.delivery_backoff_ms/0`
  doubling, capped at `Limits.delivery_backoff_cap_ms/0`.
  """
  @spec backoff_ms(pos_integer()) :: pos_integer()
  def backoff_ms(attempts) when is_integer(attempts) and attempts >= 1 do
    shift = min(attempts - 1, 20)
    min(Limits.delivery_backoff_ms() * Bitwise.bsl(1, shift), Limits.delivery_backoff_cap_ms())
  end

  @impl true
  def init(opts) do
    {:ok, schedule(build_state(opts))}
  end

  @impl true
  def handle_info(:tick, %{store?: false} = state), do: {:noreply, state}

  def handle_info(:tick, state) do
    {:noreply, state |> run_tick() |> rearm()}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # A crash report prints the reason: a tick's exception can quote the report
  # row it was sending (the destination, the brief, what was said), so it
  # prints as its codes (`Call.Printable.reason/1`). A held mark carries a
  # failed send's error, which can quote what it was sending, so the state
  # prints which calls have a mark held, never the marks. The `:tick` message
  # holds no call's words. OTP reports the crash's stack past this callback,
  # with the top frame's arguments of a function clause it fails.
  @impl true
  def format_status(status) when is_map(status) do
    status
    |> Map.replace_lazy(:reason, &Printable.reason/1)
    |> Map.replace_lazy(:state, &printable_state/1)
  end

  defp printable_state(%{held: held} = state) when is_map(held),
    do: %{state | held: Map.keys(held)}

  defp printable_state(state), do: state

  # --- state ---------------------------------------------------------------------

  defp build_state(opts) do
    repo = Keyword.get(opts, :repo, Repo)

    %{
      timer_enabled?: Keyword.get(opts, :timer_enabled, true),
      store?: Repo.enabled?(server: repo),
      timer: nil,
      failed_ticks: 0,
      held: %{},
      repo_opts:
        Repo.periodic_opts(repo, Keyword.get(opts, :repo_timeout_ms, Timeouts.repo_call())),
      interval_ms: Keyword.get(opts, :interval_ms, Limits.delivery_tick_ms()),
      max_attempts: Limits.max_report_delivery_attempts(),
      delivery_opts: Keyword.get(opts, :delivery_opts, []),
      now_fn: Keyword.get(opts, :now_fn, &DateTime.utc_now/0)
    }
  end

  defp schedule(%{timer_enabled?: true, store?: false} = state) do
    Logger.info("phone call reports: durable memory is off, so there are none to deliver")
    state
  end

  defp schedule(%{timer_enabled?: true} = state),
    do: %{state | timer: Process.send_after(self(), :tick, state.interval_ms)}

  defp schedule(state), do: state

  defp rearm(%{timer_enabled?: true} = state),
    do: %{
      state
      | timer:
          Process.send_after(
            self(),
            :tick,
            max(state.interval_ms, Limits.delivery_min_rearm_ms())
          )
    }

  defp rearm(state), do: state

  # --- tick ----------------------------------------------------------------------

  defp run_tick(state) do
    now = state.now_fn.()

    case Ledger.pending_reports(now, Limits.max_reports_per_tick(), state.repo_opts) do
      {:ok, rows} -> state |> forget_settled(rows) |> attempt_each(rows, now) |> tick_works()
      {:error, reason} -> tick_failed(reason, state)
    end
  end

  # A mark is held only while the store may still list its row as pending and
  # due. A read cut at the tick's limit can leave out a row still due, so only
  # a read that came back whole shows a row no longer listed: one settled by a
  # write that landed after all (this worker's own, late, or the hand-off's).
  defp forget_settled(state, rows) do
    if length(rows) < Limits.max_reports_per_tick(),
      do: %{state | held: Map.take(state.held, Enum.map(rows, & &1.id))},
      else: state
  end

  defp attempt_each(state, rows, now), do: Enum.reduce(rows, state, &attempt(&1, &2, now))

  defp tick_failed(reason, %{failed_ticks: 0} = state) do
    Logger.warning("phone call delivery ticks are failing: #{inspect(reason)}")
    %{state | failed_ticks: 1}
  end

  defp tick_failed(_reason, state), do: %{state | failed_ticks: state.failed_ticks + 1}

  defp tick_works(%{failed_ticks: 0} = state), do: state

  defp tick_works(state) do
    Logger.info("phone call delivery ticks work again after #{state.failed_ticks} failed ticks")
    %{state | failed_ticks: 0}
  end

  defp attempt(row, state, now) do
    case Map.fetch(state.held, row.id) do
      :error -> send_report(row, state, now)
      {:ok, mark} -> row |> Map.merge(mark) |> resume(state, now)
    end
  end

  # `row` is the row as the mark this worker holds for it left it. Its next
  # attempt is made only when it is still pending and its backoff has ended;
  # otherwise the report was sent, or is out of attempts, or waits, and only
  # the mark is written again.
  defp resume(row, state, now) do
    if row.report_status == "pending" and due?(row, now),
      do: send_report(row, state, now),
      else: write(row.id, %{}, state)
  end

  defp due?(%{next_delivery_at: %DateTime{} = at}, now), do: DateTime.compare(at, now) != :gt
  defp due?(_row, _now), do: true

  defp send_report(row, state, now) do
    attempt = (Map.get(row, :delivery_attempts) || 0) + 1

    case Delivery.deliver(row, attempt, state.delivery_opts) do
      {:ok, :sent} -> write(row.id, %{report_status: "written", delivered_at: now}, state)
      {:error, reason} -> write(row.id, failure(row.id, attempt, now, reason, state), state)
    end
  end

  defp failure(call_id, attempt, now, reason, state) do
    error = Delivery.bounded_error(reason)

    if attempt >= state.max_attempts do
      Logger.warning("phone call #{call_id} report unconfirmed after #{attempt} attempts")

      %{
        report_status: "delivery_unconfirmed",
        delivery_attempts: attempt,
        last_delivery_error: error
      }
    else
      %{
        delivery_attempts: attempt,
        next_delivery_at: DateTime.add(now, backoff_ms(attempt), :millisecond),
        last_delivery_error: error
      }
    end
  end

  # Writes `fields` over whatever mark is already held for the call, so a mark
  # the store refused is never lost under the one after it.
  defp write(call_id, fields, state) do
    mark = state.held |> Map.get(call_id, %{}) |> Map.merge(fields)

    case Ledger.mark_report(call_id, mark, state.repo_opts) do
      {:ok, _row} -> recorded(call_id, state)
      {:error, reason} -> hold(call_id, mark, reason, state)
    end
  end

  defp recorded(call_id, state) do
    if Map.has_key?(state.held, call_id) do
      Logger.info("phone call #{call_id} report state recorded")
    end

    %{state | held: Map.delete(state.held, call_id)}
  end

  defp hold(call_id, mark, reason, state) do
    unless Map.has_key?(state.held, call_id) do
      Logger.warning(
        "phone call #{call_id} report state not recorded (#{inspect(reason)}); " <>
          "it is held and written again on the next tick"
      )
    end

    %{state | held: Map.put(state.held, call_id, mark)}
  end
end
