defmodule FermixCore.Tools.OfferReplies do
  @moduledoc """
  Offer the owner two or three short answers to the question a reply ends
  with, which a Fermix app that draws them shows under the reply as chips;
  picking one sends the chip's words as the owner's own message.

  Offered only where they are drawn (`advertise?/1`, re-checked in
  `execute/2`): a top-level turn on one of Fermix's app channels
  (`FermixCore.Prompt.ChannelPresentation.app_channel?/1`: a phone app's, or
  a computer app's companion connection) whose session named `choices` in
  its hello, which the session stamps on the turn's message
  (`draws_choices`) and the turn runner carries into the loop context. So
  the tool is absent on every other channel, on an app that named none, in
  a scheduled or background run, in a delegated worker, and on a call's
  hand-off, whose reply is said, or shown in the chat as text
  (`FermixCore.Prompt.ChannelPresentation.channel_of/1`). There the model
  writes the options in words, as it does everywhere.

  A call is refused, in a sentence the model can act on, by the one rule
  every `choices` block is held to (`FermixCore.ReplyBlocks.check_choices/1`,
  which the codec checks the block by too), so a set the tool keeps is never
  one the wire refuses. A kept set goes to the reply's blocks holder under the
  turn's conversation (`FermixCore.ReplyBlocks.put_choices/3`), in place of
  any set the turn offered before; the app's reply takes it and draws it
  after every other block, under a reply that has words
  (`FermixCore.ReplyBlocks.build/2`). The text stands alone: the model is told
  to name every answer in the reply and never to point at the chips.
  """

  @behaviour FermixCore.Capabilities.Builtin.Tool

  alias FermixCore.Capabilities.Builtin.Tool
  alias FermixCore.Prompt.ChannelPresentation
  alias FermixCore.ReplyBlocks
  alias FermixCore.Temporal.Access
  alias FermixCore.Tools.Telemetry, as: ToolTelemetry

  @not_offered "offer_replies works only on a turn from a Fermix app that shows offered " <>
                 "answers. Write the options in your reply instead."

  @impl true
  @spec name() :: String.t()
  def name, do: "offer_replies"

  @impl true
  @spec description() :: String.t()
  def description do
    "Offer two or three short answers to the question your reply ends with. They are drawn " <>
      "under the reply, and picking one sends that answer as the owner's message. Use " <>
      "it only when the reply ends by asking the owner to choose among two or three short " <>
      "answers, never for an open question or one with more answers, and never for a " <>
      "question an approval card asks. Each answer is plain words, with no emoji, symbol " <>
      "or formatting. Call it before you write the reply: your reply is your last " <>
      "response, the one with no tool calls, and text written beside a tool call is " <>
      "replaced. The reply still names every answer in words; never tell the owner to tap " <>
      "or click, and never mention buttons or chips."
  end

  @impl true
  @spec parameters() :: map()
  def parameters do
    %{
      type: "object",
      required: ["choices"],
      properties: %{
        choices: %{
          type: "array",
          minItems: 2,
          maxItems: ReplyBlocks.max_choices(),
          items: %{type: "string", minLength: 1, maxLength: ReplyBlocks.max_choice_chars()},
          description:
            "The answers, each the words the owner would send: plain text on one line, no " <>
              "link, no Markdown, not starting with /, no two alike."
        }
      }
    }
  end

  @impl true
  def when_to_use do
    "Only when your reply ends by asking the owner to choose among two or three short " <>
      "answers: never for an open question or one with more answers, and never as the only " <>
      "place an answer is written. Call it before writing the reply's final text, which has " <>
      "no tool calls."
  end

  @impl true
  def failure_modes do
    [
      %{tag: "not_offered", description: "the turn's app does not show offered answers"},
      %{tag: "count", description: "not two or three answers"},
      %{tag: "not_text", description: "an answer is not text"},
      %{tag: "empty", description: "an answer is empty"},
      %{tag: "too_long", description: "an answer is past 32 characters"},
      %{tag: "character", description: "an answer holds a character a chip never holds"},
      %{tag: "edge_space", description: "an answer starts or ends with a space"},
      %{tag: "command", description: "an answer starts with /"},
      %{tag: "link", description: "an answer holds a link"},
      %{tag: "card_answer", description: "an answer is an approval card's answer"},
      %{tag: "same", description: "two answers are the same"}
    ]
  end

  @impl true
  def requires_setup, do: nil

  # Like `react`, it changes only how this turn's reply is shown on its
  # channel, and only where that channel draws it.
  @impl true
  def category, do: :channel

  @doc """
  Offered only to a top-level turn on an app channel whose session draws
  chips (`draws_choices`), the reply of which is written rather than said
  (moduledoc). Discovered via `function_exported?` at
  `Capabilities.Advertisement.prepare/2`; the same check re-runs in
  `execute/2`, and the turn runner asks it before telling the turn that the
  app draws chips.
  """
  @spec advertise?(map()) :: boolean()
  def advertise?(context) when is_map(context) do
    Map.get(context, :draws_choices) == true and
      ChannelPresentation.app_channel?(ChannelPresentation.channel_of(context)) and
      not Access.worker?(context)
  end

  @impl true
  @spec execute(map(), Tool.context()) :: {:ok, Tool.tool_result()}
  def execute(args, context) when is_map(args) and is_map(context) do
    start = System.monotonic_time(:millisecond)
    outcome = offer(args, context)
    duration = System.monotonic_time(:millisecond) - start
    result = result(outcome)

    ToolTelemetry.exec(name(), context, match?({:ok, _chips}, outcome), duration,
      input: args,
      result: {:ok, result},
      metadata: error_metadata(outcome)
    )

    {:ok, result}
  end

  defp offer(args, context) do
    if advertise?(context),
      do: keep(Map.get(args, "choices"), context),
      else: {:error, "not_offered", @not_offered}
  end

  # The set goes to the reply's blocks holder (the context's `:reply_blocks`,
  # a test's own) under the turn's conversation, once the block's rule takes it.
  defp keep(choices, context) do
    case ReplyBlocks.check_choices(choices) do
      :ok ->
        :ok =
          context
          |> Map.get(:reply_blocks, ReplyBlocks)
          |> ReplyBlocks.put_choices(Map.fetch!(context, :conversation_key), choices)

        {:ok, choices}

      {:error, refusal} ->
        {:error, tag(refusal), refusal(refusal) <> " Nothing was offered."}
    end
  end

  defp result({:ok, choices}), do: Tool.success(offered(choices))
  defp result({:error, _tag, sentence}), do: Tool.error(sentence)

  defp error_metadata({:ok, _choices}), do: %{}

  defp error_metadata({:error, tag, sentence}),
    do: %{error_code: tag, error_summary: sentence}

  defp offered(choices) do
    "Offered #{Enum.map_join(choices, ", ", &inspect/1)}. They are drawn under your reply, " <>
      "and picking one sends it as the owner's message. Now write your reply: end it with " <>
      "the question and name every answer in words. Never mention buttons or chips, and " <>
      "never tell the owner to tap or click. Calling offer_replies again replaces these " <>
      "answers."
  end

  defp tag(refusal) when is_atom(refusal), do: Atom.to_string(refusal)
  defp tag({rule, _chip}), do: Atom.to_string(rule)

  defp refusal(:count), do: "offer_replies takes two or three answers."
  defp refusal(:not_text), do: "Each answer is a string of plain words."
  defp refusal({:empty, _chip}), do: "An answer is empty: each answer needs words."

  defp refusal({:too_long, chip}),
    do:
      "#{inspect(chip)} is longer than #{ReplyBlocks.max_choice_chars()} characters: shorten it."

  defp refusal({:character, chip}) do
    "#{inspect(chip)} holds a character an answer cannot: write it as plain words, so drop " <>
      "the emoji, symbol or formatting, on one line with ordinary spaces and none of " <>
      "* _ ` ~ [ ] < > | #."
  end

  defp refusal({:edge_space, chip}), do: "#{inspect(chip)} starts or ends with a space."

  defp refusal({:command, chip}),
    do: "#{inspect(chip)} starts with /: an answer is never a command."

  defp refusal({:link, chip}),
    do: "#{inspect(chip)} holds a link: an answer is plain words, never a link."

  defp refusal({:card_answer, chip}) do
    "#{inspect(chip)} is an answer on an approval card: an offered answer never reads as " <>
      "one, and a question an approval card asks gets no offered answers."
  end

  defp refusal({:same, chip}),
    do: "#{inspect(chip)} is the same as another answer: make each answer different."
end
