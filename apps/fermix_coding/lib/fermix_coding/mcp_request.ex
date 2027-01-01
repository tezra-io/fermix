defmodule FermixCoding.McpRequest do
  @moduledoc """
  What an MCP server asks of the owner through a harness while its tool runs: a form to
  fill in, or a link to open. Codex and Claude Code both pass it on to their client and
  take the protocol's own answer, so one card serves both. A server writes every word of
  its request but its name, so each card names it. The protocol has a second no, `cancel`,
  after which the turn goes on as well: a card has the one, as its `cancel` ends the turn.
  """
  alias FermixCoding.Form

  @refusal [{"deny", "Decline", %{"action" => "decline"}}]
  @accept %{"action" => "accept"}
  @shown ~w(serverName message mode url requestedSchema)

  @typedoc "What a card's choice stands for: the answer itself, or a form's fields to fill it from."
  @type reply :: map() | {:form, %{String.t() => Form.taken()}}

  @doc """
  The card of a request in the words Codex gives it (`serverName`, `requestedSchema`), with
  its `kind` and its fields, which come in the order `propertyOrder` names where there is
  one. A request in no shape a card can show can only be refused, and shows its raw form.
  """
  @spec card(map()) :: {String.t(), map(), [map()]}
  def card(request) when is_map(request) do
    with %{"serverName" => server, "message" => message} <- request,
         true <- name?(server) and is_binary(message),
         {:ok, kind, detail, choices, fields} <- asked(request["mode"], request) do
      title = "MCP server #{server} needs input"
      {kind, %{title: title, detail: detail, choices: choices ++ @refusal}, fields}
    else
      _unreadable -> {"elicitation", raw(request), []}
    end
  end

  @doc "Whether a card can show `name` on one line as it is, with nothing in it that hides or turns text."
  @spec name?(term()) :: boolean()
  def name?(name) do
    is_binary(name) and byte_size(name) in 1..120 and String.trim(name) != "" and
      not String.match?(name, ~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u)
  end

  # The request names a link by `url` alone, and a form by its schema alone.
  defp asked("url", %{"url" => url, "message" => message} = request)
       when is_binary(url) and url != "" do
    if is_nil(request["requestedSchema"]) do
      detail = message <> "\n\nLink: #{url}\n\nOpen the link, then choose Continue."
      {:ok, "elicitation", detail, [{"allow_once", "Continue", @accept}], []}
    else
      :error
    end
  end

  defp asked(mode, request) when mode in [nil, "form"] do
    with nil <- request["url"],
         {:ok, %{detail: words}, fields, taken} <- Form.card(request) do
      detail = Enum.join(title(request["requestedSchema"]) ++ [words], "\n\n")
      form(String.trim(detail), ordered(fields, request["propertyOrder"]), taken)
    else
      _unreadable -> :error
    end
  end

  defp asked(_mode, _request), do: :error

  defp title(%{"title" => title}) when is_binary(title) and title != "", do: [title]
  defp title(_schema), do: []

  defp ordered(fields, [_ | _] = names) do
    place = names |> Enum.with_index() |> Map.new()
    Enum.sort_by(fields, &Map.get(place, &1["id"], map_size(place)))
  end

  defp ordered(fields, _none), do: fields

  # A form with nothing to fill in asks for a yes, which takes words to say yes to.
  defp form("", [], _taken), do: :error

  defp form(detail, [], _taken),
    do: {:ok, "elicitation", detail, [{"allow_once", "Accept", accepted(%{})}], []}

  defp form(detail, fields, taken),
    do: {:ok, "question", detail, [{"submit", "Answer", {:form, taken}}], fields}

  defp raw(request) do
    detail = request |> Map.take(@shown) |> Jason.encode!(pretty: true)
    %{title: "MCP server needs input", detail: detail, choices: @refusal}
  end

  @doc "The answer a harness takes for the owner's choice, whose `answers` are the form's."
  @spec answer(reply(), map()) :: {:ok, map()} | :error
  def answer({:form, taken}, answers) when is_map(taken) and is_map(answers) do
    with {:ok, content} <- Form.content(taken, answers), do: {:ok, accepted(content)}
  end

  # A no needs no answers, and takes none along.
  def answer(%{"action" => no} = reply, answers) when no != "accept" and is_map(answers),
    do: {:ok, reply}

  def answer(reply, answers) when is_map(reply) and answers == %{}, do: {:ok, reply}
  def answer(_reply, _answers), do: :error

  defp accepted(content), do: Map.put(@accept, "content", content)
end
