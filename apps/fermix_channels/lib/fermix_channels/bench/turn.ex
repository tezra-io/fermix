defmodule FermixChannels.Bench.Turn do
  @moduledoc """
  One benchmark turn through the gateway, and the barrier that says it ended.

  `dispatch!/2` stamps the turn's receipt and ingests its message through the
  gateway into the environment's queue. The turn's reply closure sends each
  part through the environment's channel send (`env.send`) and tells the
  dispatching process what it sent, what the channel answered, when, and
  whether the turn's own task sent it: the queue runs a turn in a task it
  starts, which names the queue among its callers, while the queue answers
  for a turn whose task died from processes it spawns, which name none.

  `await!/3` waits, on events alone, until the turn has ended, and only then
  judges it, on everything it did:

    * a turn whose task sent a reply has ended once that task's exit is seen.
      The task sends its parts, then its outcome, then exits, and the signals
      one process sends another arrive in the order it sent them, so by then
      every part it sent and its own outcome have arrived, and every event it
      emitted has been recorded. A task already gone when it is monitored
      leaves no exit reason (`:noproc`), so an outcome the queue still owes it
      is waited for;
    * a turn whose task died is answered by the queue from two processes of
      its own, the error reply from one and `{:failed, {:crashed, reason}}`
      from the other, in either order: the crash outcome ends it, and so does
      the error reply once the outcome is known or none is expected
      (`expect.outcome` is `:none`: a real channel adapter attaches no
      turn-result callback).

  It is then judged, in this order: crashed (`:turn_crashed`), no reply of its
  own (`:no_reply`), a part the channel refused (`:send_rejected`), parts
  other than exactly its scenario's (`:wrong_reply`), a task that never
  exited (`:timeout`), no terminal outcome (`:no_terminal_outcome`), another
  outcome (`:wrong_outcome`).

  A crash is judged first only where it is seen: by the exit of a task that
  sent a part of its own, or by the queue's crash outcome. A channel
  end-to-end turn whose task dies before it sends a part shows neither. Its
  scenario expects no outcome, because those turns have no turn-result
  callback in production code, so no crash outcome arrives; and its task,
  having sent no part of its own, is never monitored. Such a turn ends on the
  queue's error reply and is judged `:no_reply`, its detail saying so: the
  queue sends that reply for a task that died and for one it could not start,
  and the barrier cannot tell which.

  Every stamp is the monotonic clock in microseconds. Each wait is bounded by
  `FermixChannels.Bench.Runner.reply_timeout_ms/0`, the bound on a turn that
  hangs, never a measurement.
  """

  alias FermixChannels.Bench.InvalidRun
  alias FermixChannels.Bench.Runner
  alias FermixChannels.Gateway
  alias FermixChannels.Gateway.Message
  alias FermixChannels.Gateway.Queue

  # A turn that ends as its scenario defines sends its one part, its outcome
  # and its exit; a turn whose task died, the queue's reply and outcome. A
  # turn not ended after one event more than those has sent parts beyond its
  # scenario's, and is judged on what it sent.
  @max_events 4

  @type t :: %{
          ref: reference(),
          id: String.t(),
          channel: String.t(),
          chat_id: String.t(),
          content: String.t(),
          received_us: integer()
        }

  @spec dispatch!(map(), Message.t()) :: t()
  def dispatch!(%{send: send_fn} = env, %Message{} = message) when is_function(send_fn, 2) do
    ref = make_ref()
    owner = self()
    queue = GenServer.whereis(env.queue)
    true = is_pid(queue)

    reply_fn = fn part ->
      result = send_fn.(message, part)
      own? = queue in Process.get(:"$callers", [])
      send(owner, {:bench_reply, ref, part, result, own?, self(), now()})
      result
    end

    received_us = now()

    :ok =
      Gateway.ingest([message],
        channel: env.channel,
        agent: Queue,
        agent_server: env.queue,
        conversation_store: env.conversation_store,
        reply_fn: reply_fn
      )

    %{
      ref: ref,
      id: message.id,
      channel: message.channel,
      chat_id: message.chat_id,
      content: message.content,
      received_us: received_us
    }
  end

  @doc """
  Waits for `turn` to end and holds it to its scenario: exactly the one part
  `expect.reply`, accepted by the channel, and the terminal outcome
  `expect.outcome`. Returns its clocks in microseconds from receipt:
  `reply_us` to its reply, `outcome_us` to its outcome (`nil` when none is
  expected). Raises `FermixChannels.Bench.InvalidRun` naming what the turn did
  instead.
  """
  @spec await!(map(), t(), %{reply: term(), outcome: term()}) :: %{
          reply_us: non_neg_integer(),
          outcome_us: non_neg_integer() | nil
        }
  def await!(env, turn, %{reply: _reply, outcome: _outcome} = expect) do
    initial = %{own: [], outside: [], monitor: nil, outcome: nil, exit: nil, timed_out: false}
    ended = collect(turn, expect.outcome, initial, @max_events)

    case verdict(ended, expect) do
      :ok -> clocks(ended, turn)
      {reason, detail} -> raise InvalidRun, scenario: env.name, reason: reason, detail: detail
    end
  end

  defp clocks(%{own: [%{at: reply_at} | _earlier], outcome: outcome}, turn) do
    outcome_us = if outcome, do: elem(outcome, 1) - turn.received_us
    %{reply_us: reply_at - turn.received_us, outcome_us: outcome_us}
  end

  defp collect(_turn, _expected, acc, 0), do: acc

  defp collect(turn, expected, acc, budget) do
    if ended?(acc, expected),
      do: acc,
      else: collect(turn, expected, receive_event(turn, acc), budget - 1)
  end

  defp ended?(%{timed_out: true}, _expected), do: true
  defp ended?(%{outcome: {{:failed, {:crashed, _reason}}, _at}}, _expected), do: true
  defp ended?(%{exit: exit}, _expected) when exit not in [nil, :noproc], do: true

  defp ended?(%{exit: :noproc, outcome: outcome}, expected),
    do: outcome != nil or expected == :none

  defp ended?(%{own: [], outside: [_ | _], outcome: outcome}, expected),
    do: outcome != nil or expected == :none

  defp ended?(_acc, _expected), do: false

  defp receive_event(%{ref: ref, id: id}, %{monitor: monitor} = acc) do
    receive do
      {:bench_reply, ^ref, part, result, true, task, at} ->
        own_part(acc, %{part: part, result: result, at: at}, task)

      {:bench_reply, ^ref, part, _result, false, _sender, _at} ->
        %{acc | outside: acc.outside ++ [part]}

      {:bench_outcome, ^id, outcome, at} ->
        %{acc | outcome: {outcome, at}}

      {:DOWN, ^monitor, :process, _task, reason} ->
        %{acc | exit: reason}
    after
      Runner.reply_timeout_ms() -> %{acc | timed_out: true}
    end
  end

  # The first part of the turn's own names its task, which is then monitored.
  defp own_part(%{monitor: nil} = acc, entry, task),
    do: %{acc | own: [entry], monitor: Process.monitor(task)}

  defp own_part(acc, entry, _task), do: %{acc | own: [entry | acc.own]}

  defp verdict(acc, expect) do
    parts = Enum.reverse(acc.own)
    refused = Enum.find(parts, &(&1.result != :ok))

    cond do
      crashed?(acc) ->
        {:turn_crashed, crash_detail(acc)}

      parts == [] ->
        {:no_reply, no_reply_detail(acc, expect.outcome)}

      refused ->
        {:send_rejected,
         "the channel refused #{inspect(refused.part)}: #{inspect(refused.result)}"}

      Enum.map(parts, & &1.part) != [expect.reply] ->
        {:wrong_reply, wrong_reply_detail(parts, expect)}

      acc.exit == nil ->
        {:timeout, "its task ran on #{Runner.reply_timeout_ms()} ms after its reply"}

      expect.outcome == :none ->
        :ok

      true ->
        outcome_verdict(acc, expect.outcome)
    end
  end

  defp outcome_verdict(%{outcome: nil, exit: exit}, _expected),
    do: {:no_terminal_outcome, "its task exited (#{inspect(exit)}) without a terminal outcome"}

  defp outcome_verdict(%{outcome: {expected, _at}}, expected), do: :ok

  defp outcome_verdict(%{outcome: {outcome, _at}}, expected),
    do:
      {:wrong_outcome,
       "the turn ended #{inspect(outcome)}; its scenario ends #{inspect(expected)}"}

  defp crashed?(%{outcome: {{:failed, {:crashed, _reason}}, _at}}), do: true
  defp crashed?(%{exit: exit}), do: exit not in [nil, :normal, :noproc]

  defp crash_detail(%{exit: exit, outcome: outcome, outside: outside}) do
    "its task died (exit #{inspect(exit)}, outcome #{inspect(outcome && elem(outcome, 0))})" <>
      queue_reply(outside)
  end

  defp no_reply_detail(%{outside: [], timed_out: true}, _expected),
    do: "the turn sent no reply within #{Runner.reply_timeout_ms()} ms"

  # A channel end-to-end turn: the moduledoc says why a crash is not seen.
  defp no_reply_detail(%{outside: [_ | _] = outside}, :none) do
    "its task sent no reply of its own" <>
      queue_reply(outside) <>
      ", as it does for a task that died or never started; which is not seen here: " <>
      "the turn expects no outcome, its channel having no turn-result callback, " <>
      "and its task, having sent nothing of its own, was never monitored"
  end

  defp no_reply_detail(%{outside: outside, outcome: outcome}, _expected) do
    "its task sent no reply of its own (outcome #{inspect(outcome && elem(outcome, 0))})" <>
      queue_reply(outside)
  end

  defp queue_reply([]), do: ""
  defp queue_reply(parts), do: "; the queue sent #{parts_text(parts)} for it"

  defp wrong_reply_detail(parts, expect) do
    "the turn sent #{parts_text(Enum.map(parts, & &1.part))}; " <>
      "its scenario sends #{inspect(expect.reply)} and nothing else"
  end

  defp parts_text(parts), do: Enum.map_join(parts, ", ", &inspect/1)

  defp now, do: System.monotonic_time(:microsecond)
end
