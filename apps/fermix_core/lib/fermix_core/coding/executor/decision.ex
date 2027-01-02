defmodule FermixCore.Coding.Executor.Decision do
  @moduledoc """
  A projection of one live provider request. Native ids and reply handles
  remain on the computer. No provider decision is implicit in a dismissal.
  """
  alias FermixCoding.Wire
  alias FermixCore.Capabilities.AccessGate
  alias FermixCore.Coding.Protocol
  alias FermixCore.Text

  @choices ~w(allow_once allow_session save_rule deny cancel submit)
  @kinds ~w(command edit permission question tool network elicitation plan)
  @budget 196_608
  # Those whose card shows what would run.
  @runs ~w(command permission tool network)
  # What a reader could not see, or what turns the text around it (`shown/2`).
  @unseen ~r/(?!\r\n|[\n\t])[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u
  @unseen_in_words ~r/(?!\r\n|[\n\t\x{200C}\x{200D}])[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u
  # What is kept of a request once it was refused, in bytes (`step`).
  @title_bytes 200
  @detail_bytes 400

  @spec issue(map(), map(), String.t()) :: {:ok, map()} | {:error, atom()}
  def issue(
        %{
          "ref" => ref,
          "kind" => kind,
          "title" => title,
          "detail" => detail,
          "choices" => choices
        } = event,
        r,
        worker
      )
      when is_binary(ref) and kind in @kinds and is_binary(title) and is_binary(detail) and
             is_list(choices) and length(choices) in 1..16 and is_binary(worker) do
    with true <- byte_size(Jason.encode!(event)) <= @budget,
         true <- Enum.all?(choices, &choice?/1),
         {:ok, item} <- item(Map.get(event, "item_id")),
         {:ok, fields} <- fields(Map.get(event, "fields", [])) do
      id = Protocol.id()
      {title, detail} = {shown(title, kind), shown(detail, kind)}

      digest =
        Protocol.digest(%{thread: r.thread_id, turn: r.turn_id, worker: worker, request: event})

      options = Enum.map(choices, fn c -> {Protocol.id(), c} end)

      menu = for {key, c} <- options, do: offered(key, c)

      view = %{
        decision_id: id,
        turn_id: r.turn_id,
        task_id: r.task_id,
        kind: kind,
        item_id: item,
        title: title,
        detail: detail,
        digest: digest,
        choices: menu,
        fields: Enum.map(fields, & &1.view)
      }

      display(event, %{
        id: id,
        ref: ref,
        # Its place among the cards open with it: the oldest lists first.
        asked: System.unique_integer([:monotonic]),
        digest: digest,
        worker: worker,
        view: view,
        confirmation_key: :crypto.strong_rand_bytes(32),
        choices: Map.new(options),
        fields: fields,
        # The request as it is shown, whatever its view has room for.
        step: %{
          title: Text.truncate_utf8(title, @title_bytes),
          detail: Text.truncate_utf8(detail, @detail_bytes)
        }
      })
    else
      _ -> {:error, :unsupported_decision}
    end
  end

  def issue(_, _, _), do: {:error, :unsupported_decision}

  # `reason` is said of a choice that takes the owner's words on it alone.
  defp offered(key, %{"label" => label, "kind" => kind} = choice) do
    label = visible(label)
    offer = %{id: key, label: label, kind: kind, requires_confirmation: kind == "save_rule"}
    if choice["reason"], do: Map.put(offer, :reason, true), else: offer
  end

  # A text of a harness's as its owner reads it. A character that draws nothing, or that turns the
  # text around it, would have them allow another thing than what they read, so its escape stands
  # in its place. Line ends and tabs stay. So do, in words and in the change of a file, the two
  # joiners that some scripts and emoji are written with.
  defp shown(text, kind) when kind in @runs, do: visible(text)
  defp shown(text, _kind), do: String.replace(text, @unseen_in_words, &AccessGate.visible/1)

  defp visible(text), do: String.replace(text, @unseen, &AccessGate.visible/1)

  @doc "A card for an app that can send no reason: none of its choices says that it takes one."
  @spec unreasoned(map()) :: map()
  def unreasoned(%{choices: choices} = view),
    do: %{view | choices: Enum.map(choices, &Map.delete(&1, :reason))}

  def unreasoned(header) when is_map(header), do: header

  defp display(%{"blocked_reason" => "action_too_large"}, card), do: decline_only(card)

  defp display(_, card) do
    if byte_size(Jason.encode!(card.view)) <= 31_000, do: {:ok, card}, else: decline_only(card)
  end

  # A partial command or patch is never actionable. Retain only actual
  # negative responses. There is no implicit or synthesized answer.
  defp decline_only(card) do
    negative = Enum.filter(card.view.choices, &(&1.kind in ["deny", "cancel"]))

    view =
      Map.merge(card.view, %{
        blocked_reason: "action_too_large",
        title: "Action too large to display",
        detail: "The complete action is unavailable. Select a refusal below or stop the turn.",
        choices: negative,
        fields: []
      })

    if negative == [] do
      {:error, :unsupported_decision}
    else
      safe = Map.take(card.choices, Enum.map(negative, & &1.id))
      {:ok, %{card | view: view, choices: safe, fields: []}}
    end
  end

  # The live or history item of the step the request gates, when the agent
  # names one, so an app shows that step waiting while the card is open.
  defp item(nil), do: {:ok, nil}
  defp item(id) when is_binary(id) and byte_size(id) in 1..128, do: {:ok, id}
  defp item(_id), do: {:error, :invalid_item}

  defp choice?(%{"id" => id, "label" => text, "kind" => kind} = choice)
       when is_binary(id) and is_binary(text) and
              byte_size(text) in 1..1024 and kind in @choices,
       do: valid_rule?(kind, choice["rule"]) and choice["reason"] in [nil, true]

  defp choice?(_), do: false

  defp valid_rule?("save_rule", rule) when is_map(rule) and map_size(rule) == 4 do
    Enum.all?(~w(match destination impact revoke), fn k ->
      is_binary(rule[k]) and byte_size(visible(rule[k])) in 1..4096
    end)
  end

  defp valid_rule?("save_rule", _), do: false
  defp valid_rule?(_, value), do: is_nil(value)

  defp fields(list) when is_list(list) and length(list) <= 12 do
    fields =
      for %{"id" => key, "label" => label} = f <- list,
          is_binary(key) and is_binary(label),
          valid_options?(Map.get(f, "options", []), f["free_text"] == true),
          f["takes"] in [nil, "whole_number", "number"],
          do: field(key, label, f)

    if length(fields) == length(list) and length(Enum.uniq_by(fields, & &1.key)) == length(fields),
      do: {:ok, fields},
      else: {:error, :invalid_fields}
  end

  defp fields(_), do: {:error, :invalid_fields}

  defp valid_options?([], free), do: free

  defp valid_options?(items, _) when is_list(items) and length(items) <= 24 do
    Enum.all?(items, fn
      %{"label" => l, "value" => v} when is_binary(l) and is_binary(v) and l != "" and v != "" ->
        true

      _ ->
        false
    end)
  end

  defp valid_options?(_, _), do: false

  defp field(key, label, f) do
    id = Protocol.id()

    options =
      for %{"value" => value, "label" => word} <- Map.get(f, "options", []),
          is_binary(value) and is_binary(word),
          do: {Protocol.id(), value, word}

    labels = for {choice, _, word} <- options, do: %{id: choice, label: shown(word, "question")}

    view = %{
      field_id: id,
      label: shown(label, "question"),
      options: labels,
      multiple: f["multiple"] == true,
      free_text: f["free_text"] == true
    }

    # Said of a field that may stay empty alone: every other needs its answer.
    view = if f["required"] == false, do: Map.put(view, :required, false), else: view
    values = Map.new(options, fn {k, v, _} -> {k, v} end)
    %{view: view, key: key, values: values, takes: f["takes"]}
  end

  @doc "Issue a confirmation for this pairing, this exact offered rule and this live action window."
  @spec preview(map(), map(), String.t()) :: {:ok, map()} | {:error, atom()}
  def preview(card, req, actor) when is_map(card) and is_map(req) and is_binary(actor) do
    with true <- card.digest == req["digest"],
         %{"kind" => "save_rule", "rule" => rule} <- card.choices[req["choice_id"]] do
      {:ok,
       %{
         rule: Map.new(rule, fn {part, text} -> {part, visible(text)} end),
         confirmation_id: confirmation(card, req, actor),
         decision_id: card.id,
         choice_id: req["choice_id"],
         digest: card.digest
       }}
    else
      false -> {:error, :changed_action}
      _ -> {:error, :invalid_choice}
    end
  end

  @doc """
  The answer that refuses what `card` asks leave for: its plain no, or, where its harness has
  none, the one that ends its turn. `:error` for a request with neither, one whose answer takes
  fields, a question and a plan, none of which a no settles.
  """
  @spec no(map()) :: {:ok, map()} | :error
  def no(card) when is_map(card) do
    case refusal(card) do
      %{id: id} -> {:ok, %{"decision_id" => card.id, "choice_id" => id, "digest" => card.digest}}
      nil -> :error
    end
  end

  defp refusal(%{fields: [], view: %{kind: kind, choices: choices}})
       when kind not in ~w(question plan) do
    Enum.find(choices, &(&1.kind == "deny")) || Enum.find(choices, &(&1.kind == "cancel"))
  end

  defp refusal(_card), do: nil

  @typedoc """
  A request as the run that it waits in reads it (`OneShot`): in the words of its card, whose
  `detail` is nil where Code itself has no room for it, and with the choices that the run may
  pass on, which are two or none.
  """
  @type request :: %{
          decision_id: String.t(),
          digest: String.t(),
          title: String.t(),
          detail: String.t() | nil,
          choices: [%{id: String.t(), kind: String.t()}]
        }

  @doc """
  `card` for the run that it waits in. Its choices are the one that allows it once and the one
  that refuses it (`no/1`), in this order. A card without both, or with more than one that allows
  it once, has none for a run: its answer needs all of the card.
  """
  @spec request(map()) :: request()
  def request(%{view: view} = card) do
    whole? = not is_map_key(view, :blocked_reason)

    %{
      decision_id: card.id,
      digest: card.digest,
      title: if(whole?, do: view.title, else: card.step.title),
      detail: if(whole?, do: view.detail),
      choices: yes_or_no(Enum.filter(view.choices, &(&1.kind == "allow_once")), refusal(card))
    }
  end

  defp yes_or_no([yes], %{} = no), do: Enum.map([yes, no], &Map.take(&1, [:id, :kind]))
  defp yes_or_no(_yes, _no), do: []

  @spec answer(map(), map(), String.t() | nil) :: {:ok, map()} | {:error, atom()}
  def answer(%{choices: choices} = card, req, actor \\ nil) when is_map(req) do
    with true <- req["digest"] == card.digest,
         {:ok, c} <- Map.fetch(choices, req["choice_id"]),
         :ok <- confirmed(c["kind"], card, req, actor),
         {:ok, why} <- reason(c, req),
         {:ok, answers} <- values(c["kind"], card.fields, Map.get(req, "answers", [])) do
      {:ok, Map.merge(%{type: "answer", ref: card.ref, choice: c["id"], answers: answers}, why)}
    else
      false -> {:error, :changed_action}
      :error -> {:error, :invalid_choice}
      {:error, reason} -> {:error, reason}
    end
  end

  defp confirmed("save_rule", card, req, actor) do
    token = req["confirmation_id"]

    if is_binary(actor) and is_binary(token) and byte_size(token) == 43 and
         :crypto.hash_equals(token, confirmation(card, req, actor)),
       do: :ok,
       else: {:error, :confirmation_required}
  end

  defp confirmed(_, _, %{"confirmation_id" => _}, _), do: {:error, :invalid_choice}
  defp confirmed(_, _, _, _), do: :ok

  defp reason(%{"reason" => true}, %{"reason" => words}), do: {:ok, %{reason: words}}
  defp reason(_choice, %{"reason" => _words}), do: {:error, :invalid_choice}
  defp reason(_choice, _req), do: {:ok, %{}}

  defp confirmation(card, req, actor) do
    input =
      Map.take(
        req,
        ~w(action_window executor_id binding_revision expected_rev task_id turn_id decision_id choice_id digest)
      )

    msg = Protocol.digest(%{actor: actor, claim: input})
    :crypto.mac(:hmac, :sha256, card.confirmation_key, msg) |> Base.url_encode64(padding: false)
  end

  defp values(kind, _, []) when kind in ~w(deny cancel), do: {:ok, %{}}

  # A field that may stay empty is not among the answers while it is.
  defp values(_, fields, input) do
    values = Map.new(input, &{&1["field_id"], &1["value"]})
    empty? = &(&1[:required] == false and not is_map_key(values, &1.field_id))
    asked = Enum.reject(fields, &empty?.(&1.view))

    if length(input) == length(asked),
      do: results(asked, values),
      else: {:error, :answer_required}
  end

  defp results(fields, values) do
    results =
      for f <- fields,
          entry = values[f.view.field_id],
          value = selected(f, entry),
          not is_nil(value),
          into: %{},
          do: {f.key, value}

    if map_size(results) == length(fields), do: {:ok, results}, else: {:error, :invalid_answer}
  end

  defp selected(%{view: %{multiple: true}, values: opts}, list)
       when is_list(list) and length(list) in 1..24 do
    values = Enum.map(list, &Map.get(opts, &1))
    if Enum.all?(values, &is_binary/1) and Enum.uniq(values) == values, do: values
  end

  # Kept as it was typed: its driver reads the number.
  defp selected(%{takes: number}, text) when is_binary(number) and is_binary(text),
    do: if(match?({:ok, _}, Wire.number(number, text)), do: text)

  defp selected(f, text) when is_binary(text), do: f.values[text] || literal(f.view, text)
  defp selected(_, _), do: nil

  defp literal(%{free_text: true}, value), do: value
  defp literal(_, _), do: nil
end
