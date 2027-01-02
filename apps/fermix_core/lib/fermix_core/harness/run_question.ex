defmodule FermixCore.Harness.RunQuestion do
  @moduledoc """
  What the harness of a run asks, put to the chat that started the run, and the words for what
  becomes of each answer given there.

  Such a request waits as a card in Code (`Coding.Home.Runs.requests/2`), where its owner can
  answer it. The run's own process (`Harness.SessionRun`) has it said here beside that, once,
  with a token (`Harness.RequestConfirmations`) for the two answers a chat can give, yes for this
  once and no. The message is not in the history that the chat's agent reads, as no prompt for a
  confirmation is.

  A request is told without a token, as one to answer in Code, where it has not those two
  choices, where it is too long for a chat, and where the chat takes no commands. What it asks
  is its harness's text, in a block of its own, and one that could end that block is told of
  without it.
  """

  require Logger

  alias FermixCore.Coding.Executor.Decision
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.RequestConfirmations
  alias FermixCore.Harness.SessionOutcome
  alias FermixCore.Text

  # The most bytes of a request that is answered in a chat. With all that stands around it, it is
  # one message of the channel that takes the least, 2,000 characters.
  @longest 1_400
  # What is shown of one that is longer, as much as is kept of a refused step.
  @title_bytes 200
  @detail_bytes 400
  @fence "```"
  @over [:inactive, :stopping, :already_terminal, :wrong_turn]

  @typedoc """
  How the chat is reached: `send` gives it a text, and `confirmations` gives out its tokens, nil
  where nobody does.
  """
  @type seams :: %{
          send: (String.t() -> {:ok, term()} | {:error, term()}),
          confirmations: module() | nil
        }

  @doc """
  Ask the chat of the run of `row` what waits in it, for which there are `window_ms`
  milliseconds. Sending takes as long as its channel does, so it is done in a process of its
  own. A request whose message could not be sent has no token then, and waits in Code.
  """
  @spec ask(map(), Decision.request(), pos_integer(), seams()) :: :ok
  def ask(%{id: _} = row, %{decision_id: _} = asked, window_ms, %{send: _} = seams)
      when is_integer(window_ms) and window_ms > 0 do
    case token(row, asked, window_ms, seams.confirmations) do
      {:ok, _token, :existing} -> :ok
      {:ok, token, :new} -> post(row, asked, token, seams)
      :none -> post(row, asked, nil, seams)
    end
  end

  defp token(_row, _asked, _window_ms, nil), do: :none
  defp token(_row, %{choices: []}, _window_ms, _confirmations), do: :none

  defp token(row, asked, window_ms, confirmations) do
    request = Map.take(asked, [:decision_id, :digest])

    with true <- fits?(asked),
         {:ok, _token, _whether_new} = given <- confirmations.open(chat(row), request, window_ms) do
      given
    else
      false ->
        :none

      {:error, reason} ->
        Logger.info("harness run #{row.id}: its chat can answer nothing: #{inspect(reason)}")
        :none
    end
  end

  defp fits?(asked) do
    bytes = asked |> words() |> Enum.map(&byte_size/1) |> Enum.sum()
    bytes <= @longest and not ends_its_block?(asked)
  end

  defp ends_its_block?(asked), do: Enum.any?(words(asked), &String.contains?(&1, @fence))

  defp post(row, asked, token, seams) do
    text = text(row, asked, token)
    _pid = spawn(fn -> posted(seams.send.(text), row, asked, token, seams) end)
    :ok
  end

  defp posted({:ok, _sent}, _row, _asked, _token, _seams), do: :ok

  defp posted({:error, reason}, row, asked, token, seams) do
    Logger.warning(
      "harness run #{row.id}: its chat could not be told what the run asks, which can be " <>
        "answered in Code: #{inspect(reason)}"
    )

    if token, do: close(row, [asked.decision_id], :unsent, seams), else: :ok
  end

  @doc """
  These requests of the run of `row`, or all it has, can be answered in its chat no more, since
  they ended so.
  """
  @spec close(map(), [String.t()] | :all, RequestConfirmations.ended(), seams()) :: :ok
  def close(%{id: _}, _requests, _how, %{confirmations: nil}), do: :ok
  def close(%{id: _}, [], _how, _seams), do: :ok

  def close(%{id: _} = row, asked, how, seams),
    do: seams.confirmations.close(chat(row), asked, how)

  defp chat(row) do
    %{
      run_id: row.id,
      platform: row[:platform],
      destination: row[:destination],
      thread: row[:thread]
    }
  end

  # --- the words ------------------------------------------------------------------

  @doc "The message of a request: with the `token` that answers it in the chat, or without."
  @spec text(map(), Decision.request(), String.t() | nil) :: String.t()
  def text(%{id: id} = row, asked, token) do
    from = "[run #{id}] #{SessionOutcome.session(row)}, asks"
    waits = "#{how(asked, token)} The run's time goes on while it waits."

    if ends_its_block?(asked),
      do: "#{from} for an answer.\n#{waits}",
      else: Enum.join(["#{from}:", @fence] ++ shown(asked) ++ [@fence, waits], "\n")
  end

  defp how(_asked, nil), do: "It can be answered in Code only."

  defp how(%{choices: [_yes, no]}, token) do
    ends = if no.kind == "cancel", do: ", which stops the run", else: ""

    "Allow it once with `/confirm #{token}`, or refuse it with `/deny #{token}`#{ends}. " <>
      "You can also answer in Code."
  end

  defp shown(%{title: title, detail: detail} = asked) do
    if fits?(asked),
      do: words(asked),
      else: words(%{title: cut(title, @title_bytes), detail: cut(detail, @detail_bytes)})
  end

  defp words(%{title: title, detail: detail}),
    do: Enum.reject([title, detail], &(is_nil(&1) or String.trim(&1) == ""))

  defp cut(nil, _bytes), do: nil
  defp cut(text, bytes) when byte_size(text) <= bytes, do: text
  defp cut(text, bytes), do: Text.truncate_utf8(text, bytes) <> "…"

  @doc "What the chat is told of its answer, by what became of it (`Harness.Manager.answer/3`)."
  @spec said(:allow_once | :deny, :ok | {:error, term()}) :: String.t()
  def said(:allow_once, :ok), do: "Allowed once."
  def said(:deny, :ok), do: "Refused."

  def said(answer, {:error, :already_resolved}) when answer in [:allow_once, :deny],
    do: gone(:settled)

  def said(answer, {:error, :changed_action}) when answer in [:allow_once, :deny],
    do: "The request is another one by now, so your answer was not used. Answer it in Code."

  def said(answer, {:error, reason}) when answer in [:allow_once, :deny] and reason in @over,
    do: gone(:over)

  def said(answer, {:error, reason}) when answer in [:allow_once, :deny] do
    if Protocol.uncertain?(reason),
      do: "Fermix could not confirm that the run got your answer. Look at it in Code.",
      else: "Fermix could not pass your answer on. Answer it in Code."
  end

  @doc "What a chat is told that answers with a token which answers nothing any more."
  @spec gone(:settled | :over) :: String.t()
  def gone(:settled), do: "That was answered already, or the harness no longer asks for it."
  def gone(:over), do: "That run waits for no answer any more."
end
