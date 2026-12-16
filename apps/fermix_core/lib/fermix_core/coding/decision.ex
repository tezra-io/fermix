defmodule FermixCore.Coding.Decision do
  @moduledoc """
  A projection of one live provider request. Native ids and reply handles
  remain on the computer. No provider decision is implicit in a dismissal.
  """
  alias FermixCore.Coding.Native
  alias FermixCore.Coding.Protocol

  @choices ~w(allow_once allow_session save_rule allow_network deny cancel submit)
  @kinds ~w(command edit permission question tool network elicitation)
  @budget 40_000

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
         {:ok, fields} <- fields(Map.get(event, "fields", [])) do
      id = Native.id()

      digest =
        Protocol.digest(%{thread: r.thread_id, turn: r.turn_id, worker: worker, request: event})

      options = Enum.map(choices, fn c -> {Native.id(), c} end)
      menu = for {key, c} <- options, do: %{id: key, label: c["label"], kind: c["kind"]}

      view = %{
        decision_id: id,
        turn_id: r.turn_id,
        task_id: r.task_id,
        kind: kind,
        title: title,
        detail: detail,
        digest: digest,
        choices: menu,
        fields: Enum.map(fields, & &1.view)
      }

      if byte_size(Jason.encode!(view)) < 50_000 do
        {:ok,
         %{
           id: id,
           ref: ref,
           digest: digest,
           worker: worker,
           view: view,
           choices: Map.new(options),
           fields: fields
         }}
      else
        {:error, :unsupported_decision}
      end
    else
      _ -> {:error, :unsupported_decision}
    end
  end

  def issue(_, _, _), do: {:error, :unsupported_decision}

  defp choice?(%{"id" => id, "label" => text, "kind" => kind})
       when is_binary(id) and is_binary(text) and
              byte_size(text) in 1..1024 and kind in @choices,
       do: true

  defp choice?(_), do: false

  defp fields(list) when is_list(list) and length(list) <= 12 do
    fields =
      for %{"id" => key, "label" => label} = f <- list,
          is_binary(key) and is_binary(label),
          valid_options?(Map.get(f, "options", []), f["free_text"] == true),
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
    id = Native.id()

    options =
      for %{"value" => value, "label" => word} <- Map.get(f, "options", []),
          is_binary(value) and is_binary(word),
          do: {Native.id(), value, word}

    labels = for {choice, _, word} <- options, do: %{id: choice, label: word}

    view = %{
      field_id: id,
      label: label,
      options: labels,
      multiple: f["multiple"] == true,
      free_text: f["free_text"] == true
    }

    %{view: view, key: key, values: Map.new(options, fn {k, v, _} -> {k, v} end)}
  end

  @spec answer(map(), map()) :: {:ok, map()} | {:error, atom()}
  def answer(%{choices: choices} = card, req) when is_map(req) do
    with true <- req["digest"] == card.digest,
         {:ok, c} <- Map.fetch(choices, req["choice_id"]),
         {:ok, answers} <- values(c["kind"], card.fields, Map.get(req, "answers", [])) do
      {:ok, %{type: "answer", ref: card.ref, choice: c["id"], answers: answers}}
    else
      false -> {:error, :changed_action}
      :error -> {:error, :invalid_choice}
      {:error, reason} -> {:error, reason}
    end
  end

  defp values(kind, _, []) when kind in ~w(deny cancel), do: {:ok, %{}}

  defp values(_, fields, input) when length(fields) == length(input) do
    values = Map.new(input, &{&1["field_id"], &1["value"]})

    results =
      for f <- fields,
          entry = values[f.view.field_id],
          value = selected(f, entry),
          not is_nil(value),
          into: %{},
          do: {f.key, value}

    if map_size(results) == length(fields), do: {:ok, results}, else: {:error, :invalid_answer}
  end

  defp values(_, _, _), do: {:error, :answer_required}

  defp selected(%{view: %{multiple: true}, values: opts}, list)
       when is_list(list) and length(list) in 1..24 do
    values = Enum.map(list, &Map.get(opts, &1))
    if Enum.all?(values, &is_binary/1) and Enum.uniq(values) == values, do: values
  end

  defp selected(f, text) when is_binary(text), do: f.values[text] || literal(f.view, text)
  defp selected(_, _), do: nil

  defp literal(%{free_text: true}, value), do: value
  defp literal(_, _), do: nil
end
