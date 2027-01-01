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
  @sender "send_message_to_thread"
  @sent ~r/\A<codex_delegation>\n  <source_thread_id>[^<]*<\/source_thread_id>\n  <input>(.+)<\/input>\n<\/codex_delegation>\z/s
  # Codex gives the sender's thread and no name of it.
  @unnamed "Codex"

  @doc """
  The questions that a message of the owner's answers, each with its answer, when the whole
  of it is Codex's form for them. `:error` for any other.
  """
  @spec answers([term()]) :: {:ok, [Answers.asked(), ...]} | :error
  def answers([%{"type" => "text", "text" => @answered <> rest}]) do
    with [json, ""] <- String.split(rest, @answered_end, parts: 2),
         {:ok, [_ | _] = entries} <- Jason.decode(json),
         asked = Enum.flat_map(entries, &asked/1),
         true <- length(asked) == length(entries) do
      {:ok, asked}
    else
      _other -> :error
    end
  end

  def answers(blocks) when is_list(blocks), do: :error

  defp asked(%{"question" => question, "answer" => answer})
       when is_binary(question) and question != "" and is_binary(answer),
       do: [%{question: question, answers: [answer], note: nil}]

  defp asked(_entry), do: []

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
