defmodule FermixCoding.Acp.Requests do
  @moduledoc """
  What an ACP program asks of the owner: an approval of a call, or a form. Each is a card,
  and the answer goes back as the answer to that request on the connection it came on. The
  program says nothing of an answer it took, so a card is settled as its answer is sent.

  One approval the owner gave with the message: to read a file that the message names. It is
  given as it is asked for, once, and there is no card.
  """
  alias FermixCoding.Acp.Cards
  alias FermixCoding.Acp.Records
  alias FermixCoding.Acp.Rpc
  alias FermixCoding.Driver
  alias FermixCoding.Form

  @permission "session/request_permission"
  @form "elicitation/create"
  @cancelled %{
    @permission => %{"outcome" => %{"outcome" => "cancelled"}},
    @form => %{"action" => "cancel"}
  }
  # The program's other two answers are remembered. The protocol does not say for what, for
  # how long or where to take one back, so a card cannot say it either and offers neither.
  @offered %{"allow_once" => "allow_once", "reject_once" => "deny"}

  @doc "The requests that are the owner's to answer."
  @spec methods() :: [String.t(), ...]
  def methods, do: Map.keys(@cancelled)

  @doc "The answer to a request that no turn is there to ask the owner."
  @spec cancelled(term(), String.t()) :: Driver.action()
  def cancelled(id, method) when is_map_key(@cancelled, method),
    do: Rpc.result(id, @cancelled[method])

  @doc """
  Asks for the approval of `call`, a record of the turn, with the program's own answers. A call
  that only reads files which the turn's message names is allowed at once.
  """
  @spec permission(map(), term(), map(), [term()]) :: Driver.reply()
  def permission(s, id, %{"type" => "call"} = call, options) when is_list(options) do
    once = Enum.find_value(options, &once/1)

    if once && handed_over?(call, s.files),
      do: {:ok, s, [allowed(id, once)]},
      else: asks(s, id, call, options)
  end

  defp once(%{"optionId" => id, "kind" => "allow_once"}) when is_binary(id), do: id
  defp once(_other), do: nil

  # Each place the call says it reads is one of these files, by a path that came with the
  # message: as it names the file, or as the file is with every link followed. A path in any
  # other spelling, or a call that names no place, is the owner's to look at.
  defp handed_over?(%{"kind" => "read", "locations" => [_ | _] = places}, files),
    do: Enum.all?(places, &(is_map(&1) and &1["path"] in files))

  defp handed_over?(_call, _files), do: false

  defp allowed(id, option),
    do: Rpc.result(id, %{"outcome" => %{"outcome" => "selected", "optionId" => option}})

  defp asks(s, id, call, options) do
    card = Cards.call(call, s)
    choices = options |> offered(s.denied) |> informed(card.detail)
    detail = if card.detail == "", do: "The harness did not say more of it.", else: card.detail
    info = %{title: card.title, detail: detail, item_id: call["id"], choices: choices}

    if choices == [],
      do: Rpc.ended(s, :unsupported_decision, "an approval with no answer that Fermix can give"),
      else: asked(s, Cards.kind(call), info, request(id, @permission, %{}, %{}), [])
  end

  defp offered(options, denied) do
    for %{"optionId" => id, "name" => name, "kind" => kind} <- options,
        is_binary(id) and is_binary(name) and is_map_key(@offered, kind) do
      {shown, label} = choice(kind, name, denied)
      {shown, label, %{"outcome" => %{"outcome" => "selected", "optionId" => id}}}
    end
  end

  # The protocol has no word for a no that ends the turn, so the program's name for one does
  # not say that it does. The owner has to know it before the answer.
  defp choice("reject_once", _name, "ends_turn"), do: {"cancel", "Deny and stop"}
  defp choice(kind, name, _denied), do: {@offered[kind], name}

  # Nobody can say yes to what the card cannot show.
  defp informed(choices, ""), do: Enum.reject(choices, &(elem(&1, 0) == "allow_once"))
  defp informed(choices, _detail), do: choices

  @doc """
  Asks the owner to fill in a form. A question with answers to choose from, and the text the
  program has beside it for an answer of the owner's own, are one field of the card.
  """
  @spec form(map(), term(), map()) :: Driver.reply()
  def form(s, id, params) when is_map(params) do
    {asked, rooms} = joined(params)

    case Form.card(asked) do
      {:ok, info, fields, taken} ->
        choices = [{"submit", "Answer", :content}, {"deny", "Decline", %{"action" => "decline"}}]
        info = Map.merge(info, %{item_id: Records.id(params["toolCallId"]), choices: choices})
        {fields, rooms} = Enum.map_reduce(fields, %{}, &roomy(&1, &2, rooms))
        asked(s, "question", info, request(id, @form, taken, rooms), fields)

      :error ->
        Rpc.ended(s, :unsupported_decision, "a form in no shape a card can show")
    end
  end

  # What an answer is read by: what each field takes, and for a question that has room for
  # another answer, where that goes and which answers are the question's own.
  defp request(id, method, taken, rooms),
    do: %{id: id, method: method, taken: taken, rooms: rooms}

  # The program asks a question as two fields: its answers, and a plain text of the same name
  # with `_other` after it. To the owner that is one question, so the text is left out of the
  # form. Where the program needs either answered, they stay two.
  defp joined(%{"requestedSchema" => %{"properties" => properties} = schema} = params)
       when is_map(properties) do
    needed = List.wrap(schema["required"])

    rooms =
      for {id, %{"type" => "string"} = question} <- properties,
          is_map_key(question, "oneOf") or is_map_key(question, "enum"),
          room = id <> "_other",
          plain?(properties[room]) and id not in needed and room not in needed,
          into: %{},
          do: {id, room}

    left = Map.drop(properties, Map.values(rooms))
    {put_in(params, ["requestedSchema", "properties"], left), rooms}
  end

  defp joined(params), do: {params, %{}}

  defp plain?(%{"type" => "string"} = text),
    do: not Enum.any?(~w(oneOf enum format pattern), &is_map_key(text, &1))

  defp plain?(_other), do: false

  defp roomy(%{"id" => id, "options" => options} = field, kept, rooms)
       when is_map_key(rooms, id) do
    own = Enum.map(options, & &1["value"])
    {Map.put(field, "free_text", true), Map.put(kept, id, {rooms[id], own})}
  end

  defp roomy(field, kept, _rooms), do: {field, kept}

  # The engine ends a turn that asks more at once than it can show.
  defp asked(s, kind, info, request, fields) do
    {card, handle} = Driver.question(kind, info, request, fields)
    {:ok, put_in(s.pending[handle.ref], handle), [{:event, card}]}
  end

  @doc """
  The owner's answer. A request that is settled or was taken back takes none, and one the
  card never offered ends the turn.
  """
  @spec answer(map(), map()) :: Driver.reply()
  def answer(s, %{"ref" => ref, "choice" => choice, "answers" => answers}) when is_map(answers) do
    case Map.pop(s.pending, ref) do
      {nil, _pending} -> Driver.rejected(s, "answer")
      {handle, left} -> answered(%{s | pending: left}, handle, choice, answers)
    end
  end

  def answer(_s, _control), do: {:error, :invalid_choice}

  defp answered(s, handle, choice, answers) do
    with {:ok, reply} <- Map.fetch(handle.replies, choice),
         {:ok, result} <- reply(reply, handle, answers) do
      {:ok, s, [Rpc.result(handle.id, result), resolved(handle)]}
    else
      :error -> {:error, :invalid_choice}
    end
  end

  defp reply(:content, handle, answers) do
    with {:ok, content} <- Form.content(handle.taken, answers),
         do: {:ok, %{"action" => "accept", "content" => placed(content, handle.rooms)}}
  end

  defp reply(result, _handle, answers) when answers == %{}, do: {:ok, result}
  defp reply(_result, _handle, _answers), do: :error

  # An answer that is none of the question's own is the owner's words, which go in its room.
  defp placed(content, rooms), do: Map.new(content, &place(&1, rooms[elem(&1, 0)]))

  defp place(answer, nil), do: answer
  defp place({id, value}, {room, own}), do: if(value in own, do: {id, value}, else: {room, value})

  @doc "The program takes back the request it made under `id`, which is still to be answered."
  @spec withdrawn(map(), term()) :: Driver.reply()
  def withdrawn(s, id) do
    case Enum.find(s.pending, fn {_ref, handle} -> handle.id === id end) do
      {ref, handle} ->
        taken_back = Rpc.refusal(id, :request_cancelled, "Cancelled")
        {:ok, %{s | pending: Map.delete(s.pending, ref)}, [taken_back, resolved(handle)]}

      nil ->
        {:ok, s, []}
    end
  end

  @doc "Cancels every open request, as the protocol asks of a client that stops a turn."
  @spec cancel(map()) :: {map(), [Driver.action()]}
  def cancel(s) do
    open = Map.values(s.pending)
    answers = for handle <- open, do: cancelled(handle.id, handle.method)
    {%{s | pending: %{}}, answers ++ Enum.map(open, &resolved/1)}
  end

  defp resolved(handle), do: {:event, %{"type" => "resolved", "ref" => handle.ref}}
end
