defmodule FermixCoding.Codex.Messages do
  @moduledoc """
  What Codex writes into a thread for the agent in a form of its own, though a person or
  another session said it: the owner's answers to questions it asked while it worked on, and
  the message another Codex session sent. Only what was said is read, never the form.
  """
  alias FermixCoding.Answers
  alias FermixCoding.SessionMessage

  @answered "<send_user_message_question_reply>\n"
  @answered_end "\n</send_user_message_question_reply>"
  # The tool that asked. An answer names it, with the item and the part that it answers.
  @asks "request_user_input_async"
  @sender "send_message_to_thread"
  @sent ~r/\A<codex_delegation>\n  <source_thread_id>[^<]*<\/source_thread_id>\n  <input>(.+)<\/input>\n<\/codex_delegation>\z/s
  # Codex gives the sender's thread and no name of it.
  @unnamed "Codex"

  @doc """
  The questions that a message of the owner's answers, each with its answer, when the whole
  of it is Codex's form for them. `:error` for any other.
  """
  @spec answers([term()]) :: {:ok, [Answers.asked(), ...]} | :error
  def answers(blocks) when is_list(blocks), do: entries(blocks, &asked/1)

  @doc """
  The parts of questions that such a message answers, each the item that asked and the place
  of the part in it, from 0. `:error` for a message of any other form.
  """
  @spec answered([term()]) :: {:ok, [{String.t(), non_neg_integer()}, ...]} | :error
  def answered(blocks) when is_list(blocks), do: entries(blocks, &part/1)

  # Every entry of the message as `read` has it, where it can read each.
  defp entries([%{"type" => "text", "text" => @answered <> rest}], read) do
    with [json, ""] <- String.split(rest, @answered_end, parts: 2),
         {:ok, [_ | _] = entries} <- Jason.decode(json),
         known = Enum.flat_map(entries, read),
         true <- length(known) == length(entries) do
      {:ok, known}
    else
      _other -> :error
    end
  end

  defp entries(_blocks, _read), do: :error

  @doc "The message that answers the parts of the question `item`, in that form."
  @spec answer(String.t(), [{String.t(), String.t()}, ...]) :: String.t()
  def answer(item, [_ | _] = said) when is_binary(item) do
    entries =
      for {{question, answer}, n} <- Enum.with_index(said) do
        part = Jason.encode!([@asks, item, n])
        %{"question" => question, "answer" => answer, "questionItemId" => part}
      end

    @answered <> Jason.encode!(entries) <> @answered_end
  end

  defp asked(%{"question" => question, "answer" => answer})
       when is_binary(question) and question != "" and is_binary(answer),
       do: [%{question: question, answers: [answer], note: nil}]

  defp asked(_entry), do: []

  defp part(%{"questionItemId" => id}) when is_binary(id) do
    case Jason.decode(id) do
      {:ok, [@asks, item, n]} when is_binary(item) and is_integer(n) and n >= 0 -> [{item, n}]
      _other -> []
    end
  end

  defp part(_entry), do: []

  @doc """
  Another session's message, which Codex keeps as what a tool gave back. `:error` for what
  any other tool did.
  """
  @spec sent(map()) :: {:ok, SessionMessage.received()} | :error
  def sent(%{"name" => @sender, "output" => output}) when is_binary(output) do
    case Regex.run(@sent, output, capture: :all_but_first) do
      [words] ->
        from = %{title: @unnamed, agent: "codex", kind: "message"}
        {:ok, %{from: from, text: unescaped(words)}}

      nil ->
        :error
    end
  end

  def sent(output) when is_map(output), do: :error

  # An ampersand is escaped first, so it is read last.
  defp unescaped(text) do
    text
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&quot;", "\"")
    |> String.replace("&apos;", "'")
    |> String.replace("&amp;", "&")
  end
end
