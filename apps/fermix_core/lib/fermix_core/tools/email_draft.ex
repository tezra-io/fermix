defmodule FermixCore.Tools.EmailDraft do
  @moduledoc """
  Show the owner an email draft as a card under the reply, on a Fermix app
  that draws email drafts: the mailbox it would leave from, who it would go
  to, its subject and its body. A draft only shows: the tool sends nothing
  and saves nothing in the mailbox, and sending still takes the owner's OK and
  the mail plugin's own send tool, as it does with no card.

  Offered only where the card is drawn and a mail could be sent
  (`advertise?/1`, re-checked in `execute/2`): a top-level turn on one of
  Fermix's app channels (`FermixCore.Prompt.ChannelPresentation.app_channel?/1`:
  a phone app's, or a computer app's companion connection) whose session
  named `email_drafts` in its hello, which the session stamps on the turn's
  message (`draws_email_drafts`) and the turn runner carries into the loop
  context, while at least one mail plugin of the known set (`gmail`,
  `agentmail`) is ready by the plugin status ladder (`ready_mailboxes/0`),
  read once as the turn begins into its context's `:mailboxes`. So the tool
  is absent on every other channel, on an app that named none, in a
  scheduled or background run, in a delegated worker, and on a call's
  hand-off, whose reply is said, or shown in the chat as text
  (`FermixCore.Prompt.ChannelPresentation.channel_of/1`). There the model
  writes the draft out, as it does everywhere.

  From is written by the engine: the mailbox's plugin id and its manifest's
  display name, never the model's, and its address when there is one,
  Gmail's signed-in account (`FermixCore.Plugins.Status.account_label/1`)
  or, for AgentMail, the inbox the draft names (`inbox_id`) when that id is
  itself a bare address. The engine does not check that inbox is the
  owner's when it drafts: AgentMail refuses to send from one that is not. An
  id that is no bare address is named neither on the card nor in the words'
  first line, but on a header line of its own, `- Inbox:`, so the model's
  next turn, which knows the draft only from its words, can tell which inbox
  the draft was made from.

  Every field is held to the one draft rule the codec checks a block by
  (`FermixCore.ReplyBlocks.check_message/1` for the model's fields,
  `check_draft/1` for the whole), so a draft the tool keeps is never one the
  wire refuses; a call that breaks it is refused in one sentence naming the
  field, and nothing is kept. A kept draft gets an id of the engine's and its
  words (`text`), whose first line reads alone, as an app tells of a reply
  that is its card alone, and goes to the reply's blocks holder under the
  turn's conversation, in call order, at most three a turn
  (`FermixCore.ReplyBlocks.put_draft/3`). When the turn ends, the turn runner
  seals them and writes their words after the reply's sentence
  (`FermixCore.Agents.TurnRunner`), so every reader that draws no card, the
  model's next turn among them, reads each draft in words.

  A kept draft's result tells the model how to reply: one short sentence that
  does not repeat the draft and asks whether to send it, unless the owner
  said not to send or asked only to see, check or rephrase it. Once the turn
  holds two or three drafts (the count `FermixCore.ReplyBlocks.put_draft/3`
  answers), a later draft's result replaces that guidance: versions of one
  mail ask which one to send, separate mails whether to send them, which
  only the model can tell apart. On a turn offered `offer_replies` (its own
  `advertise?/1`, the `draws_choices` stamp), the result adds that
  question's answers, offered first: "Send it" and "Not now" for one draft;
  for more, at most three that each say what would go, such as one per
  version or "Send both" and "Not now", or none and the question in words
  where no three cover it. The turn's description (`dynamic_description/1`)
  names `offer_replies` only on such a turn, under the same exception, since
  the model may offer answers in the draft's own step, before any result.
  The engine never offers them itself, since whether the owner wants to send
  is the model's judgement; on any other turn the reply asks in words. A
  picked answer is the owner's own message, an OK exactly as typed words
  are, and sending still goes through the mail plugin's own send tool.

  Category `:delivery`, not `:channel`: a call delivers nothing while the turn
  runs, so the rule of one channel call per model step, which orders what a
  channel is sent, does not hold it, and the two or three drafts a request
  asks for are made in one step.

  Telemetry through `Tools.Telemetry.exec/5`; a refusal is tagged with the
  rule it broke, and its sentence names a field and a position, never an
  address or the mail's words.
  """

  @behaviour FermixCore.Capabilities.Builtin.Tool

  require Logger

  alias FermixCore.Capabilities.Builtin.Tool
  alias FermixCore.Plugins.Registry, as: PluginRegistry
  alias FermixCore.Plugins.Status, as: PluginStatus
  alias FermixCore.Prompt.ChannelPresentation
  alias FermixCore.ReplyBlocks
  alias FermixCore.Temporal.Access
  alias FermixCore.Tools.OfferReplies
  alias FermixCore.Tools.Telemetry, as: ToolTelemetry

  # The mail plugins a draft can name, in the order a schema lists them.
  @mail_plugins ["gmail", "agentmail"]
  @message_fields ["to", "cc", "bcc", "subject", "body"]
  @max_inbox_id_bytes 254
  @inbox_id_refused ~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u

  @not_offered "email_draft works only on a turn from a Fermix app that shows email drafts, " <>
                 "with a mail plugin connected. Write the draft out in your reply instead."

  @typedoc """
  A mailbox a draft can leave from: the mail plugin's id, its display name,
  and its address when the engine knows one.
  """
  @type mailbox :: %{plugin: String.t(), name: String.t(), address: String.t() | nil}

  @impl true
  @spec name() :: String.t()
  def name, do: "email_draft"

  # The copy registered at boot, which names no `offer_replies`: what a turn
  # offered no answers reads, and what a reader with no turn (the audit
  # export) sees. A turn reads `dynamic_description/1`.
  @impl true
  @spec description() :: String.t()
  def description, do: description_with(false)

  @doc """
  The description a turn reads (`Capabilities.Advertisement`). The model reads
  it before it calls anything, and may offer answers in the same step as the
  draft, before any result: so `offer_replies` is named only on a turn
  offered it (`OfferReplies.advertise?/1`), under the exception that holds
  for asking at all. A function of that stamp alone, so it changes only when
  the app's hello does and the provider's cached prompt prefix holds.
  """
  @spec dynamic_description(map()) :: String.t()
  def dynamic_description(context) when is_map(context),
    do: description_with(OfferReplies.advertise?(context))

  defp description_with(offers?) do
    "Show the owner an email you drafted as a card under your reply: the mailbox it " <>
      "would leave from, the recipients, the subject and the body. One draft per " <>
      "call, at most three in a turn. It sends nothing and saves nothing in the mailbox: " <>
      "sending still needs the owner's OK, then the mail plugin's own send tool. Call it " <>
      "before you write your reply, which is your last response, the one with no tool calls. " <>
      "The reply must not repeat the draft: write one short sentence, usually asking whether " <>
      "to send it#{described_answers(offers?)}, unless the owner said not to send, or asked " <>
      "only to see, check or rephrase."
  end

  defp described_answers(true), do: " and offering its answers with offer_replies"
  defp described_answers(false), do: ""

  @impl true
  @spec parameters() :: map()
  def parameters, do: parameters_with(@mail_plugins)

  @doc """
  Per-turn schema: `mailbox` is an enum of exactly the mail plugins ready for
  the turn: the context's `:mailboxes`, which the turn runner reads once as
  a turn that draws drafts begins, so `advertise?/1`, this schema and
  `execute/2` read one list, or `ready_mailboxes/0` where a context carries
  none.
  """
  @spec dynamic_parameters(map()) :: map()
  def dynamic_parameters(context) when is_map(context),
    do: parameters_with(Enum.map(mailboxes(context), & &1.plugin))

  defp parameters_with(plugins) do
    addresses = %{
      type: "array",
      minItems: 1,
      maxItems: ReplyBlocks.max_recipients(),
      items: %{type: "string"}
    }

    %{
      type: "object",
      required: ["mailbox", "to", "subject", "body"],
      properties: %{
        mailbox: %{
          type: "string",
          enum: plugins,
          description: "The mail plugin the mail would be sent with."
        },
        inbox_id: %{
          type: "string",
          description:
            "AgentMail only: the inbox the mail would leave from, as AgentMail names it."
        },
        to: Map.put(addresses, :description, "Bare addresses, local@domain: no name, no <>."),
        cc: Map.put(addresses, :description, "Bare addresses; leave it out when there are none."),
        bcc:
          Map.put(addresses, :description, "Bare addresses; leave it out when there are none."),
        subject: %{type: "string", minLength: 1, description: "One line."},
        body: %{
          type: "string",
          minLength: 1,
          description: "The mail's plain text, exactly as it would be sent."
        }
      }
    }
  end

  @impl true
  def when_to_use do
    "Whenever you show the owner an email you wrote for them before it is sent: one call per " <>
      "draft, before the reply, and then a reply of one short sentence that does not repeat " <>
      "the draft. Never to send a mail, and never to save one in the mailbox's own drafts."
  end

  @impl true
  def failure_modes do
    [
      %{
        tag: "not_offered",
        description: "the turn's app shows no drafts, or no mail plugin is connected"
      },
      %{tag: "mailbox", description: "the mailbox is not a connected mail plugin"},
      %{tag: "inbox_id", description: "the inbox_id is not one line of text"},
      %{tag: "count", description: "a recipient list holds no address or more than 20"},
      %{tag: "address", description: "a recipient is not a bare address"},
      %{tag: "missing", description: "the subject or the body is missing"},
      %{tag: "empty", description: "the subject or the body is empty"},
      %{tag: "not_text", description: "the subject or the body is not UTF-8 text"},
      %{tag: "too_long", description: "the subject is past 250 bytes, or the body past 16 KiB"},
      %{
        tag: "character",
        description:
          "the subject holds a line break, or the subject or the body a control character"
      },
      %{tag: "full", description: "the turn already holds three drafts"}
    ]
  end

  @impl true
  def requires_setup, do: nil

  @impl true
  def category, do: :delivery

  @doc """
  Offered only to a top-level turn on an app channel whose session draws
  email drafts (`draws_email_drafts`), the reply of which is written rather
  than said, while a mail plugin is ready (moduledoc). Discovered via
  `function_exported?` at `Capabilities.Advertisement.prepare/2`; the same
  check re-runs in `execute/2`. The cheap checks come first, so a turn on
  any other channel reads no plugin.
  """
  @spec advertise?(map()) :: boolean()
  def advertise?(context) when is_map(context),
    do: drawn?(context) and mailboxes(context) != []

  defp drawn?(context) do
    Map.get(context, :draws_email_drafts) == true and
      ChannelPresentation.app_channel?(ChannelPresentation.channel_of(context)) and
      not Access.worker?(context)
  end

  @doc """
  The mail plugins of the known set (`gmail`, `agentmail`) that are installed
  and ready by the plugin status ladder (`FermixCore.Plugins.Status.status/1`),
  in that order, each with its manifest's display name (its id, logged, when
  a card could not show that name) and, for Gmail, the address of the
  account sign-in stored when it is a bare address
  (`FermixCore.ReplyBlocks.address?/1`). Reads the plugin manifests, the
  config and the auth store; never the network. A registry that cannot be
  read is logged, and no mailbox is ready.
  """
  @spec ready_mailboxes() :: [mailbox()]
  def ready_mailboxes do
    case PluginRegistry.list() do
      {:ok, plugins} ->
        plugins
        |> Enum.filter(&(&1.name in @mail_plugins and PluginStatus.status(&1) == :ready))
        |> Enum.sort_by(&Enum.find_index(@mail_plugins, fn name -> name == &1.name end))
        |> Enum.map(&mailbox/1)

      {:error, reason} ->
        Logger.error("email_draft: the plugin registry could not be read: #{inspect(reason)}")
        []
    end
  end

  defp mailbox(plugin) do
    %{plugin: plugin.name, name: mailbox_name(plugin), address: account_address(plugin)}
  end

  # The manifest's display name, or the plugin's id where a card could not
  # show it (`FermixCore.ReplyBlocks.mailbox_name?/1`), so a draft the tool
  # keeps never names a mailbox the wire refuses.
  defp mailbox_name(plugin) do
    if ReplyBlocks.mailbox_name?(plugin.display_name) do
      plugin.display_name
    else
      Logger.warning(
        "email_draft: #{plugin.name}'s display name is not one line of 1 to " <>
          "#{ReplyBlocks.max_mailbox_name_bytes()} bytes; its drafts name it #{plugin.name}"
      )

      plugin.name
    end
  end

  defp account_address(%{name: "gmail"} = plugin) do
    address = PluginStatus.account_label(plugin)
    if ReplyBlocks.address?(address), do: address
  end

  defp account_address(_plugin), do: nil

  # The list the turn runner read once as the turn began, or, for a context
  # that carries none, the mailboxes ready now.
  defp mailboxes(context), do: Map.get_lazy(context, :mailboxes, &ready_mailboxes/0)

  @impl true
  @spec execute(map(), Tool.context()) :: {:ok, Tool.tool_result()}
  def execute(args, context) when is_map(args) and is_map(context) do
    start = System.monotonic_time(:millisecond)
    outcome = draft(args, context)
    duration = System.monotonic_time(:millisecond) - start
    result = result(outcome, context)

    ToolTelemetry.exec(name(), context, match?({:ok, _draft, _held}, outcome), duration,
      input: args,
      result: {:ok, result},
      metadata: error_metadata(outcome)
    )

    {:ok, result}
  end

  defp draft(args, context) do
    with {:ok, ready} <- offered(context),
         {:ok, mailbox} <- chosen_mailbox(args, ready),
         {:ok, inbox_id} <- inbox_id(mailbox, args),
         message = message(args),
         :ok <- check(message) do
      keep(new_draft(mailbox, inbox_id, message), context)
    end
  end

  # The mailboxes ready for a turn that draws the card, or the refusal that
  # tells the model to write the draft out: the gate `advertise?/1` asks.
  defp offered(context) do
    case drawn?(context) and mailboxes(context) do
      [_ready | _more] = ready -> {:ok, ready}
      _undrawn_or_none -> {:error, "not_offered", @not_offered}
    end
  end

  defp chosen_mailbox(args, ready) do
    case Enum.find(ready, &(&1.plugin == Map.get(args, "mailbox"))) do
      nil -> refuse(:mailbox, "mailbox must be a connected mail plugin: #{names(ready)}.")
      mailbox -> {:ok, mailbox}
    end
  end

  defp names(ready), do: Enum.map_join(ready, " or ", & &1.plugin)

  # The inbox an AgentMail draft names, one line of text, or none; any other
  # mailbox has no inbox of the model's choosing.
  defp inbox_id(%{plugin: "agentmail"}, %{"inbox_id" => id}) when is_binary(id) do
    if id != "" and byte_size(id) <= @max_inbox_id_bytes and String.valid?(id) and
         not Regex.match?(@inbox_id_refused, id),
       do: {:ok, id},
       else: refuse(:inbox_id, "inbox_id is the AgentMail inbox's id: one line of text.")
  end

  defp inbox_id(%{plugin: "agentmail"}, %{"inbox_id" => id}) when not is_nil(id),
    do: refuse(:inbox_id, "inbox_id is the AgentMail inbox's id: one line of text.")

  defp inbox_id(_mailbox, _args), do: {:ok, nil}

  # The model's fields of the draft: a `cc` or `bcc` it gave empty, or as
  # null, is no list at all, as the block leaves the key out.
  defp message(args) do
    args
    |> Map.take(@message_fields)
    |> Map.reject(fn {key, value} -> key in ["cc", "bcc"] and value in [nil, []] end)
  end

  defp check(message) do
    case ReplyBlocks.check_message(message) do
      :ok -> :ok
      {:error, refusal} -> refuse(rule(refusal), refusal(refusal))
    end
  end

  defp new_draft(mailbox, inbox_id, message) do
    from = from(mailbox, inbox_id)

    draft =
      message
      |> Map.put("draft_id", draft_id())
      |> Map.put("from", from)

    Map.put(draft, "text", words(draft, inbox_line(mailbox, inbox_id)))
  end

  # The mailbox as the card names it: AgentMail's address is the inbox the
  # draft names when that id is itself a bare address, and no other key is a
  # null. Whether that inbox is the owner's is not checked here: AgentMail
  # refuses to send from one that is not.
  defp from(%{plugin: "agentmail"} = mailbox, inbox_id),
    do: from_with(mailbox, if(ReplyBlocks.address?(inbox_id), do: inbox_id))

  defp from(mailbox, _inbox_id), do: from_with(mailbox, mailbox.address)

  defp from_with(mailbox, nil), do: %{"plugin" => mailbox.plugin, "name" => mailbox.name}

  defp from_with(mailbox, address),
    do: %{"plugin" => mailbox.plugin, "name" => mailbox.name, "address" => address}

  # `dr_` and ten of 0-9a-z: five random bytes as lower-case hex.
  defp draft_id, do: "dr_" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)

  # An AgentMail inbox the first line cannot name, being no bare address, as
  # a header line labelled as the inbox, never as an address: the model's next
  # turn knows the draft only from its words, and reads here which inbox to
  # send from. An inbox that is an address is in the first line; Gmail has
  # none to name.
  defp inbox_line(%{plugin: "agentmail"}, inbox_id) when is_binary(inbox_id) do
    if ReplyBlocks.address?(inbox_id), do: [], else: ["- Inbox: #{inbox_id}"]
  end

  defp inbox_line(_mailbox, _inbox_id), do: []

  # The draft in words, for every reader that draws no card and for the
  # model's next turn, which knows the draft only from them: a first line
  # that reads alone, the header as a list, so a reader that joins plain
  # lines keeps them apart, then the body exactly as it would be sent.
  defp words(draft, inbox_line) do
    recipients =
      [{"To", draft["to"]}, {"Cc", draft["cc"]}, {"Bcc", draft["bcc"]}]
      |> Enum.reject(fn {_label, addresses} -> is_nil(addresses) end)
      |> Enum.map(fn {label, addresses} -> "- #{label}: #{Enum.join(addresses, ", ")}" end)

    header = inbox_line ++ recipients ++ ["- Subject: #{draft["subject"]}"]
    Enum.join([first_line(draft["from"]), Enum.join(header, "\n"), draft["body"]], "\n\n")
  end

  # The mailbox in brackets when it has an address, and only then: an
  # AgentMail inbox id that is no bare address is the model's words, which
  # a reader of this line must not take for a mailbox (`inbox_line/2` names
  # it in the header).
  defp first_line(from) do
    case Map.get(from, "address") do
      nil -> "Email draft from #{from["name"]}, not sent"
      address -> "Email draft from #{from["name"]} (#{address}), not sent"
    end
  end

  # A kept draft with the number of drafts its turn now holds, which its
  # result's guidance reads.
  defp keep(draft, context) do
    holder = Map.get(context, :reply_blocks, ReplyBlocks)

    case ReplyBlocks.put_draft(holder, Map.fetch!(context, :conversation_key), draft) do
      {:ok, held} ->
        {:ok, draft, held}

      {:error, :full} ->
        refuse(
          :full,
          "This turn already shows #{ReplyBlocks.max_drafts()} drafts, the most one reply " <>
            "carries: write your reply now."
        )
    end
  end

  defp refuse(tag, sentence) when is_atom(tag),
    do: {:error, Atom.to_string(tag), sentence <> " Nothing was kept."}

  defp result({:ok, draft, held}, context),
    do: Tool.success(drafted(draft, held, OfferReplies.advertise?(context)))

  defp result({:error, _tag, sentence}, _context), do: Tool.error(sentence)

  defp error_metadata({:ok, _draft, _held}), do: %{}

  defp error_metadata({:error, tag, sentence}),
    do: %{error_code: tag, error_summary: sentence}

  # What the reply says of the draft: one short sentence that asks whether
  # to send it, unless the owner said not to send or asked only to see, check
  # or rephrase it, and, on a turn offered `offer_replies` (`offers?`), that
  # question's answers offered first. The model offers them, never the
  # engine: whether to ask is its judgement.
  defp drafted(draft, held, offers?) do
    name = draft["from"]["name"]

    "Drafted the mail to #{Enum.join(draft["to"], ", ")} from #{name}. It shows as a card " <>
      "under your reply; nothing was sent, and nothing was saved in #{name}. Do not repeat " <>
      "the draft in your reply: write one short sentence " <>
      asked(held, offers?) <>
      " Sending still needs the owner's OK, then the mail plugin's own send tool."
  end

  defp asked(1, offers?) do
    "that asks whether to send it, unless the owner said not to send or asked only to see, " <>
      "check or rephrase it." <> first_answers(offers?)
  end

  # A later draft's guidance replaces the earlier result's, which two calls
  # of one step both read. Versions of one mail and separate mails ask
  # different questions, which only the model can tell apart.
  defp asked(held, offers?) do
    "about this turn's #{held} drafts; this replaces what an earlier draft's result said of " <>
      "the reply. If they are versions of one mail, it asks which one to send; if they are " <>
      "separate mails, it asks whether to send them; it asks nothing of sending if the owner " <>
      "said not to send or asked only to see, check or rephrase them." <> later_answers(offers?)
  end

  defp first_answers(false), do: ""

  defp first_answers(true) do
    " When you ask, first call offer_replies with two answers in the owner's words, such as " <>
      ~s("Send it" and "Not now".)
  end

  # At most three answers, each saying what would go: three versions leave
  # no room for a fourth, "Not now".
  defp later_answers(false), do: ""

  defp later_answers(true) do
    " When you ask, first call offer_replies with two or three answers that each say " <>
      ~s(exactly what would go, such as one per version, or "Send both" and "Not now"; ) <>
      "where no three answers cover it, ask in words and offer none."
  end

  # The rule a refusal is tagged with, for telemetry.
  defp rule({_field, {:address, _position}}), do: :address
  defp rule({_field, rule}) when is_atom(rule), do: rule

  defp refusal({:to, :count}),
    do: "to takes 1 to #{ReplyBlocks.max_recipients()} addresses."

  defp refusal({field, :count}),
    do:
      "#{field} takes 1 to #{ReplyBlocks.max_recipients()} addresses; leave it out when " <>
        "there are none."

  defp refusal({field, {:address, position}}) do
    "Address #{position} in #{field} is not a bare address: write it as local@domain alone, " <>
      "with no name, no space, no hidden character and none of < > , ; \"."
  end

  defp refusal({field, :missing}), do: "#{field} is required: #{what(field)}."
  defp refusal({field, :empty}), do: "#{field} is empty: write #{what(field)}."
  defp refusal({field, :not_text}), do: "#{field} must be UTF-8 text: #{what(field)}."

  defp refusal({:subject, :too_long}),
    do: "subject is longer than #{ReplyBlocks.max_subject_bytes()} bytes: shorten it."

  defp refusal({:body, :too_long}),
    do: "body is longer than #{div(ReplyBlocks.max_body_bytes(), 1024)} KiB: shorten it."

  defp refusal({:subject, :character}),
    do: "subject must be one line: no line break and no control character."

  defp refusal({:body, :character}),
    do: "body holds a control character other than a line break or a tab: remove it."

  defp what(:subject), do: "one line of text"
  defp what(:body), do: "the mail's plain text"
end
