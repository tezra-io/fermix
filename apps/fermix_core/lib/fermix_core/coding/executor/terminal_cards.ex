defmodule FermixCore.Coding.Executor.TerminalCards do
  @moduledoc """
  The requests for approval of sessions in the owner's terminals, as an app reads and
  answers them: beside the terminal's own turn in a session's replies, each under its
  turn. `TerminalRequests` holds them, and `Live` those of a turn Fermix runs. A
  request's own row in the store says which of the two has it, so that one which
  has ended is told as answered and not as unknown.
  """
  require Logger

  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Executor.TerminalRequests
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Harness.MachineStore

  @answered {:already_resolved, "This request is no longer waiting for an answer."}

  @doc """
  A session's view with the cards of its terminal: in `pending` those that wait, under the
  turn that `task` says needs an answer, and in `unconfirmed` those that were answered and
  that nothing confirms yet, where there are any. A card that came or went after `task` was
  read is in the session's next view, which the change of it asks an app to read.
  """
  @spec laid(map(), map(), map()) :: map()
  def laid(view, scope, %{terminal_cards: true, task_id: id, agent: agent} = task)
      when is_map(view) and is_map(scope) do
    case TerminalRequests.open(holder(scope), scope, id) do
      {:ok, held} ->
        waiting = for %{turn_id: turn} = card <- held.cards, turn == task.active_turn_id, do: card
        view = %{view | pending: waiting |> Enum.map(&card/1) |> Activity.headers()}
        given = Enum.map(held.unconfirmed, &given(&1, agent))
        if given == [], do: view, else: Map.put(view, :unconfirmed, given)

      {:error, reason} ->
        Logger.warning(
          "Code shows no request for approval of a terminal session: #{inspect(reason)}"
        )

        view
    end
  end

  def laid(view, scope, task) when is_map(view) and is_map(scope) and is_map(task), do: view

  @doc "Card `id` of session `task`, whole, while it can be answered, whichever of the two has it."
  @spec question(map(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def question(scope, task, id) when is_map(scope) and is_binary(task) and is_binary(id) do
    case terminals?(scope, task, id) do
      {:ok, true} -> whole(scope, task, id)
      {:ok, false} -> Live.question(scope, task, id)
      {:error, reason} -> {:error, reason}
    end
  end

  defp whole(scope, task, id) do
    case TerminalRequests.question(holder(scope), scope, task, id) do
      {:ok, card} -> {:ok, card(card)}
      {:error, :already_resolved} -> {:error, @answered}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Whether card `id` of session `task` is a terminal's. Every other is of a turn Fermix runs."
  @spec terminals?(map(), String.t(), String.t()) :: {:ok, boolean()} | {:error, term()}
  def terminals?(scope, task, id) when is_map(scope) and is_binary(task) and is_binary(id) do
    asked = {:turn, {:terminal, {:asked, {scope.home, scope.owner, task}, id}}}
    MachineStore.operation(asked, server: scope.store)
  end

  @doc """
  An app's request about the choices of a terminal's card: the rule that one saves, which
  is a read, or an answer. Either that came too late, and an answer that cannot be
  confirmed yet, is told in words of its own.
  """
  @spec control(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def control(scope, _task, %{"type" => "coding_rule_preview"} = req) when is_map(scope),
    do: told(TerminalRequests.preview(holder(scope), scope, scope.actor, req))

  def control(scope, %{agent: agent}, %{"type" => "coding_answer"} = req) when is_map(scope) do
    case TerminalRequests.answer(holder(scope), scope, scope.actor, req) do
      {:error, :outcome_unknown} -> {:error, {:outcome_unknown, unsure(agent)}}
      answered -> told(answered)
    end
  end

  defp told({:error, :already_resolved}), do: {:error, @answered}
  defp told({:error, :inactive}), do: {:error, :expired_decision}
  defp told(reply), do: reply

  @doc """
  `items` of a session's history, where each step that the owner denied from an app reads so.
  The harness records only that a hook refused it, as it does for any hook: which of its
  calls an app's answer denied is in the engine's own store. It is known once the harness
  has written the refusal, and is stored as the card ends, before that is told. So the step
  reads as failed for the moment between those two, and from then on as denied. One whose
  card ended with nobody to tell its call reads as failed. The same items come back, as many
  and in the same order, which the live view of a session counts on (`Tail`). A harness
  whose terminals ask nothing of Fermix
  (`c:FermixCore.Coding.Harness.terminal_children/0`) has none that was denied from here.
  """
  @spec denied(map(), map(), [map()]) :: {:ok, [map()]} | {:error, term()}
  def denied(scope, %{agent: agent, task_id: task}, items)
      when is_map(scope) and is_list(items) do
    failed = for %{kind: "tool_result", status: "failed", item_id: call} <- items, do: call

    if failed != [] and Harnesses.can?(agent, :terminal_children) do
      asked = {:turn, {:terminal, {:denied, task, failed}}}

      with {:ok, calls} <- MachineStore.operation(asked, server: scope.store),
           do: {:ok, declined(items, calls)}
    else
      {:ok, items}
    end
  end

  defp declined(items, []), do: items

  defp declined(items, calls) do
    Enum.map(items, fn
      %{kind: "tool_result", status: "failed", item_id: call} = item ->
        if call in calls, do: %{item | status: "declined"}, else: item

      item ->
        item
    end)
  end

  # When it was asked is the engine's own matter: the order of the cards says it.
  defp card(card), do: card |> Map.delete(:opened_at) |> Map.put(:asked_in, "terminal")

  # Nobody's answer in particular: an app shows what the owner said, not from where.
  defp given(card, agent) do
    card
    |> Map.take([:decision_id, :turn_id, :title, :answered_at])
    |> Map.merge(%{answer: Atom.to_string(card.choice), message: unsure(agent)})
  end

  # True whether or not the answer was taken, and while a slow call still runs.
  defp unsure(agent),
    do: "#{Harnesses.label(agent)} has not confirmed your answer yet. Look in the terminal."

  defp holder(scope), do: Keyword.get(scope.opts, :terminal_requests, TerminalRequests)
end
