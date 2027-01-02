defmodule FermixCoding.Codex.Terminal do
  @moduledoc """
  What a Codex session that the owner runs in a terminal asks, as a card, and what the
  owner's answer is in Codex's words.

  Codex asks in two ways. A request holds the turn until somebody answers it: its card is
  the one a turn of Fermix's has for it (`FermixCoding.Codex.Approvals`), but for the
  choices that stop the turn, since there is none of Fermix's. A question that Codex asks
  while it works on is a message of its own, and holds nothing (`question/1`): what answers
  that one is a message of the owner's.
  """
  alias FermixCoding.Codex.Approvals
  alias FermixCoding.Codex.Messages
  alias FermixCoding.Driver
  alias FermixCoding.McpRequest

  # Codex lists for a command its own stop and no plain no. It takes the plain one all the
  # same, and then goes on with the turn.
  @decides ~w(item/commandExecution/requestApproval item/fileChange/requestApproval)
  @decline {"deny", "Deny", %{"decision" => "decline"}}
  # What one card holds, as the engine takes it (`FermixCore.Coding.Executor.Decision`).
  @questions 12

  @typedoc """
  Where a request is asked: the session's folder, the owner's home, the changes of the
  item it is about where that is one that changes files, and the helper that asks: nil for
  the session itself, and `:unnamed` for one whose name is not known.
  """
  @type place :: %{
          cwd: String.t(),
          home: String.t() | nil,
          changes: [map()] | nil,
          helper: String.t() | :unnamed | nil
        }

  @typedoc "What each choice of a card stands for, by the choice's ID (`result/2`)."
  @type replies :: %{String.t() => term()}

  @doc """
  The card of the request `method`. One that could not be shown whole has none, and neither
  has one that would show nothing. `item_id` is nil, as on every card of a terminal.
  """
  @spec card(String.t(), map(), place()) ::
          {:ok, map(), replies()}
          | {:error, :unsupported_decision | :too_long_to_show | :nothing_to_show}
  def card(method, params, %{cwd: _, home: _, changes: changes, helper: helper} = place)
      when is_binary(method) and is_map(params) do
    session = Map.put(place, :patches, %{params["itemId"] => changes})

    with {:ok, kind, info, fields} <- Approvals.describe(method, params, session),
         :ok <- said(info.detail) do
      detail = Enum.join(asker(helper) ++ [info.detail], "\n\n")
      shown(kind, %{info | detail: detail, choices: choices(method, info.choices)}, fields)
    end
  end

  defp said(detail), do: if(String.trim(detail) == "", do: {:error, :nothing_to_show}, else: :ok)

  defp asker(nil), do: []

  # Codex gives each helper a name, and any word of a card is shown as it is.
  defp asker(name) do
    if McpRequest.name?(name),
      do: ["Asked by the helper #{name}."],
      else: ["Asked by a helper of this session."]
  end

  defp choices(method, offered) when method in @decides,
    do: Enum.reject(offered, &(elem(&1, 0) in ~w(deny cancel))) ++ [@decline]

  defp choices(_method, offered), do: Enum.reject(offered, &(elem(&1, 0) == "cancel"))

  defp shown(kind, info, fields) do
    {card, %{replies: replies}} =
      Driver.question(kind, Map.put(info, :item_id, nil), %{}, fields)

    if card["blocked_reason"], do: {:error, :too_long_to_show}, else: {:ok, card, replies}
  end

  @doc """
  The JSON-RPC result for the choice of a card that stands for `value`, with the `answers`
  to its fields. `:invalid` for what no choice of such a card gives.
  """
  @spec result(term(), map()) :: {:ok, map()} | :invalid
  def result(value, answers) when is_map(answers) do
    case Approvals.encode(value, answers) do
      {:ok, result} -> {:ok, result}
      _none -> :invalid
    end
  end

  @doc """
  Whether `value`, which a choice stands for, saves a rule against what is asked. Codex can
  offer one for a host of the network, and the request is refused with it.
  """
  @spec bars?(term()) :: boolean()
  def bars?(%{
        "decision" => %{"applyNetworkPolicyAmendment" => %{"network_policy_amendment" => rule}}
      }),
      do: rule["action"] == "deny"

  def bars?(_value), do: false

  @doc "What an item of a session asks without holding the turn, `:error` for one that asks nothing."
  @spec question(map()) :: {:ok, [map()]} | :error
  def question(%{
        "type" => "agentMessage",
        "delivery" => "async",
        "questions" => [_ | _] = asked
      }),
      do: {:ok, asked}

  def question(item) when is_map(item), do: :error

  @doc """
  The parts of such questions that a message of the owner's answers
  (`FermixCoding.Codex.Messages.answered/1`), `:error` for a message that answers none by name.
  """
  @spec answered(map()) :: {:ok, [{String.t(), non_neg_integer()}, ...]} | :error
  def answered(%{"content" => content}) when is_list(content), do: Messages.answered(content)
  def answered(item) when is_map(item), do: :error

  @doc """
  The card of such a question: a field for each of its parts, whose options are choices
  beside a reply in the owner's own words. It can only be answered, since a question that
  holds nothing has nothing to refuse.
  """
  @spec question_card([map()]) ::
          {:ok, map(), replies()} | {:error, :invalid_question | :too_long_to_show}
  def question_card(asked) when is_list(asked) do
    fields = for {part, n} <- Enum.with_index(asked, 1), do: field(part, n)

    if fields == [] or length(fields) > @questions or :error in fields do
      {:error, :invalid_question}
    else
      info = %{
        title: "Codex has a question",
        detail: "Answer the questions below.",
        choices: [{"submit", "Answer", :message}]
      }

      shown("question", info, fields)
    end
  end

  defp field(%{"title" => title} = part, n) when is_binary(title) do
    options = part["options"] || []

    if String.trim(title) != "" and is_list(options) and Enum.all?(options, &word?/1) do
      %{
        "id" => id(n),
        "label" => title,
        "options" => for(option <- options, do: %{"label" => option, "value" => option}),
        "free_text" => true
      }
    else
      :error
    end
  end

  defp field(_part, _n), do: :error

  defp word?(option), do: is_binary(option) and option != ""
  defp id(n), do: Integer.to_string(n)

  @doc """
  The message that answers the question of the item `id`, with the `answers` to the fields
  of its card, in the form that Codex's own terminal gives an answer in
  (`FermixCoding.Codex.Messages`).
  """
  @spec message(String.t(), [map()], map()) :: {:ok, String.t()} | :invalid
  def message(id, asked, answers) when is_binary(id) and is_list(asked) and is_map(answers) do
    said = for {part, n} <- Enum.with_index(asked, 1), do: {part["title"], answers[id(n)]}

    if Enum.all?(said, fn {_title, answer} -> is_binary(answer) end),
      do: {:ok, Messages.answer(id, said)},
      else: :invalid
  end
end
