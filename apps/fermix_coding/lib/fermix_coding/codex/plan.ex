defmodule FermixCoding.Codex.Plan do
  @moduledoc """
  Codex's plan mode, of a program that has it. In it Codex is told to change nothing, and its
  turn ends with a plan. Nothing of that asks for an approval: Codex's own screen asks what to
  do with the plan once the turn is over. So a turn of Fermix's does not end there. It asks with
  the card that Claude Code's plan has, and a yes starts Codex's next turn, which carries the
  plan out. So does a no with the owner's reason, which Codex plans on with.

  A thread stays in the mode that a turn named, so each turn names its own, Default too.
  """
  alias FermixCoding.Driver

  # What Codex's own screen sends for the owner who says yes there.
  @carry_out "Implement the plan."
  # How that message shows: no owner typed it.
  @approved %{title: "Plan approved", agent: "codex", kind: "notice"}
  @choices [
    {"allow_once", "Approve plan", :carry_out},
    {"deny", "Keep planning", :keep_planning, :reason}
  ]

  @doc """
  The mode that the turns of a launch run in, nil where its program has none: the one chosen
  with the permissions, and Default where they name none, as the owner's own settings do.
  """
  @spec mode(map()) :: String.t() | nil
  def mode(%{"plan_mode" => true} = spec), do: get_in(spec, ["permissions", "mode"]) || "default"
  def mode(spec) when is_map(spec), do: nil

  @doc """
  How a turn is told its mode, nil where the program has none. Codex then takes the model and
  the effort from here alone, so both are said: what was chosen, or what the thread has. The
  instructions of a mode are Codex's own where none are given.
  """
  @spec named(map()) :: map() | nil
  def named(%{mode: nil}), do: nil

  def named(%{mode: mode, own: own} = s) do
    settings = %{
      "model" => s.model || own["model"],
      "reasoning_effort" => s.effort || own["reasoningEffort"],
      "developer_instructions" => nil
    }

    %{"mode" => mode, "settings" => settings}
  end

  @doc "The state with the plan that `item` ends with, which is the turn's last one."
  @spec written(map(), map(), String.t()) :: map()
  def written(%{mode: "plan"} = s, %{"type" => "plan", "text" => text} = item, "item/completed")
      when is_binary(text),
      do: if(String.trim(text) == "", do: s, else: %{s | plan: %{id: item["id"], text: text}})

  def written(s, item, method) when is_map(s) and is_map(item) and is_binary(method), do: s

  @doc """
  Whether the turn that completed leaves a plan to ask about. One that the owner asked to stop
  meanwhile leaves none, and neither does one that only shortened the thread.
  """
  @spec asks?(map()) :: boolean()
  def asks?(s) when is_map(s),
    do: is_map(s.plan) and is_nil(s.compact) and not s.stopping

  @doc "Asks what to do with the plan, as the card of the item that holds it."
  @spec ask(map()) :: Driver.reply()
  def ask(%{plan: %{id: id, text: text}} = s) do
    step = if is_binary(id) and byte_size(id) in 1..120, do: id
    info = %{title: "Review the plan", detail: text, choices: @choices, item_id: step}
    {card, handle} = Driver.question("plan", info, %{id: :plan}, [])
    pending = Map.put(s.pending, handle.ref, handle)
    {:ok, %{s | stage: :planned, plan: nil, pending: pending}, [{:event, card}]}
  end

  @typedoc """
  What the owner's answer comes to: a turn of Codex's that is sent `text`, or the end of the
  turn of Fermix's. `:other` is the answer to another card, which a helper's request has.
  """
  @type decided ::
          {:go_on, map(), text :: String.t(), [Driver.action()]}
          | {:over, map(), [Driver.action()]}
          | :other
          | {:error, :invalid_choice}

  @doc "The owner's answer to the plan's card, which settles it as it is taken."
  @spec answer(map(), map()) :: decided()
  def answer(s, %{"ref" => ref, "choice" => choice, "answers" => answers} = cmd) do
    case s.pending[ref] do
      %{id: :plan, replies: %{^choice => value}} when answers == %{} ->
        settled = %{s | pending: Map.delete(s.pending, ref)}
        decided(settled, {value, cmd["reason"]}, resolved(ref))

      %{id: :plan} ->
        {:error, :invalid_choice}

      _another ->
        :other
    end
  end

  def answer(s, cmd) when is_map(s) and is_map(cmd), do: {:error, :invalid_choice}

  # The session is in Default from here on, which the engine hears as it does of a launch.
  defp decided(s, {:carry_out, nil}, closed) do
    effective = Map.put(s.effective, "mode", "default")
    next = %{s | mode: "default", effective: effective, carries_out: true}
    {:go_on, next, @carry_out, [Driver.permitted(effective), closed]}
  end

  defp decided(s, {:keep_planning, nil}, closed), do: {:over, s, [closed]}

  # As the owner's next message in Codex's own screen would be.
  defp decided(s, {:keep_planning, reason}, closed),
    do: {:go_on, %{s | carries_out: false, reason: reason}, reason, [closed]}

  @doc "The words of the owner's that the turn of Codex's which now begins was sent, if any."
  @spec told(map()) :: {map(), [Driver.action()]}
  def told(%{reason: nil} = s), do: {s, []}
  def told(%{reason: reason} = s), do: {%{s | reason: nil}, [Driver.said(reason)]}

  @doc "Every open card, settled: the program that asked is gone."
  @spec withdrawn(map()) :: {map(), [Driver.action()]}
  def withdrawn(%{pending: pending} = s),
    do: {%{s | pending: %{}}, for({ref, _handle} <- pending, do: resolved(ref))}

  defp resolved(ref), do: {:event, %{"type" => "resolved", "ref" => ref}}

  @doc """
  Who said the message that `blocks` hold, where it is the one a plan is carried out with. Codex
  keeps it as a message of the owner's, and its own screen sends the same.
  """
  @spec approved([term()]) :: {:ok, %{from: map(), text: String.t()}} | :error
  def approved([%{"type" => "text", "text" => @carry_out}]),
    do: {:ok, %{from: @approved, text: @carry_out}}

  def approved(blocks) when is_list(blocks), do: :error

  @doc """
  Whether `item` is that message typed by the owner, in the turn it started. The live view has
  it as theirs already.
  """
  @spec typed?(map(), map()) :: boolean()
  def typed?(%{carries_out: false}, %{"type" => "userMessage", "content" => blocks})
      when is_list(blocks),
      do: approved(blocks) != :error

  def typed?(s, item) when is_map(s) and is_map(item), do: false
end
