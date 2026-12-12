defmodule FermixCore.Prompt.ChannelPresentation do
  @moduledoc """
  Builds the per-turn "presentation posture" system note for the delivering
  channel (`CHANNEL_LONGFORM_PRESENTATION.md` §7).

  Same seam and same reason as `FermixCore.Prompt.CurrentDate`: the composed
  system prompt and the generated runtime section are cached per *trust profile*
  in `FermixCore.Agents.RuntimeContext`, and a profile is shared across every
  channel — so channel-varying text cannot live there. `TurnRunner` injects this
  note fresh on every turn instead.

  Unlike the date note this one never churns. It is a pure function of the
  channel and the chat type, both of which are `ConversationKey`-stable, so the
  block is byte-identical for the whole life of a conversation and adds nothing
  to the provider's prompt-cache invalidation (`TurnRunner` splices it *before*
  the date note, so the date's once-a-day change stays the only change).

  Only chat surfaces get a note. The Mac's chat window (`companion`) is not
  phone-width, so it gets one line of its own (M72 decision 5) and none of the
  shared core. `nil` for `acp`, `cli`, an unknown channel, or
  no channel at all is the correct answer rather than an error: those are
  machine and terminal surfaces (an editor client, a terminal, a scheduled run)
  where a phone-width bubble posture is simply false — a terminal renders tables
  fine and has no message-size rhythm. A missing note means "no presentation
  posture applies", which is a real state, not a failure to classify.

  The note stays thin because rendering already adapts per channel (§3.1): the
  model writes one house style and is told what kind of surface will carry it.
  """

  alias FermixCore.OpenLoops.Access, as: OpenLoopsAccess

  # OWNER AUTHORS THE FINAL TEXT. Per design §9.6, S3 ships these principles as
  # a reviewed DRAFT placement: the seam, the keying, and the byte-stability are
  # the engineering; the wording is expected to be rewritten by the operator
  # before it is considered settled. Keep them failure-class principles (name the
  # mistake to avoid), never worked examples.
  @core_lines [
    "Presentation: your reply is delivered on a phone-width chat surface, not a document page.",
    "- Lead with the answer. Preamble, method, and caveats come after it.",
    "- Keep sections short and self-contained; a long answer may arrive as several separate messages.",
    "- No markdown tables and no horizontal rules — no chat client renders them.",
    "- Keep heading depth shallow; a bold lead-in beats a stack of heading levels.",
    "- Put each link inline on the claim it supports rather than collecting them at the end.",
    "- Deep optional detail belongs in a quote block, so the main line stays readable.",
    "- Match depth to the ask: a small question gets a small answer."
  ]

  # Chat surfaces, each mapped to the one extra line that channel actually earns
  # (nil where the shared core already says everything true of it). Membership in
  # this map is what makes a channel "a chat surface" at all.
  @channel_lines %{
    "telegram" =>
      "- Telegram renders a quote block collapsed until it is tapped, so long optional detail costs the reader nothing.",
    "discord" =>
      "- Discord caps a single message near 2,000 characters; keep sections tighter here.",
    "slack" => nil,
    "signal" => nil,
    "whatsapp" => nil,
    "imessage" =>
      "- iMessage shows plain text only: no headings, bold or tables survive, so lead with the answer and keep lists short."
  }

  # Chat surfaces that are not phone-width, each with the one line it earns
  # alone, whatever the chat type: the core above is false of them. The Mac
  # chat draws the places a reply links as cards and a map (M72). A card shows
  # what the place's record has, which differs by backend (M72 §14.1): Brave
  # gives ratings, hours and prices, Apple Maps a kind and an address.
  @window_lines %{
    "companion" =>
      "Presentation: this chat shows each place from `place_search` that your reply links as a " <>
        "card with the facts the search returned for it (its kind, address, rating, hours or " <>
        "distance) and on a map, so say in a line why each place fits rather than repeating " <>
        "those facts, and still link every place by name."
  }

  # Chat types the channels report for a shared room (telegram: group/supergroup/
  # channel, slack: channel/group/mpim, discord: guild). Listed positively so an
  # unknown or absent chat type omits the line instead of guessing "group" —
  # every channel already reports "private"/"im" for a DM.
  @group_chat_types ["group", "supergroup", "channel", "guild", "mpim"]

  # Fermix's own app channels (`app_channel?/1`): a computer's app on the
  # companion socket and a phone's on the mobile wire.
  @app_channels ["companion", "mobile"]

  @doc """
  The presentation note for `channel`, or `nil` when the surface carries no
  presentation posture (machine and terminal surfaces, unknown channels).

  `chat_type` is the gateway-resolved chat context already carried on the
  inbound message metadata; a group value appends one addressing line, and an
  absent or unrecognised value simply omits it.
  """
  @spec note(String.t() | nil, String.t() | nil) :: String.t() | nil
  def note(channel, chat_type)
      when (is_binary(channel) or is_nil(channel)) and
             (is_binary(chat_type) or is_nil(chat_type)) do
    case Map.fetch(@channel_lines, channel) do
      {:ok, channel_line} -> compose(channel_line, chat_type)
      :error -> Map.get(@window_lines, channel)
    end
  end

  defp compose(channel_line, chat_type) do
    (@core_lines ++ [channel_line, group_line(chat_type)])
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  @doc """
  The channel whose lines a turn's `context` is told. On a voice call
  (`OpenLoops.Access.voice_call?/1`, since the OpenAI Realtime call's tool
  context names no channel and a channel key there would move the gates that
  read it): `"voice"` where the reply is only said, an OpenAI Realtime call or
  a Live or Grok hand-off in a private call; nil for a hand-off in a chat call
  (`:voice_conversation` `"chat"`), whose part that cannot be said is shown in
  the owner's chat as text, which draws nothing, so it is told the lines that
  write a list or a trip out. Else the turn's own `:channel`.
  """
  @spec channel_of(map()) :: String.t() | nil
  def channel_of(context) when is_map(context) do
    cond do
      not OpenLoopsAccess.voice_call?(context) -> Map.get(context, :channel)
      Map.get(context, :voice_conversation) == "chat" -> nil
      true -> "voice"
    end
  end

  @doc """
  Whether `channel` is one of Fermix's own app channels: `companion`, the
  chat of a computer's app (the Mac and Linux apps), or `mobile`, a phone
  app's. They are the only channels whose replies carry blocks a client
  draws, so the only ones a turn is told a block is drawn on, or offered a
  tool that makes one; every other channel reads the whole text.
  """
  @spec app_channel?(String.t() | nil) :: boolean()
  def app_channel?(channel) when is_binary(channel) or is_nil(channel),
    do: channel in @app_channels

  @doc """
  The line about the owner's lists (MILESTONE_85 §05), which
  `Checklists.Note.rules/3` carries on the owner's private turns only. The
  card's line goes to a turn on the Mac's chat whose connection draws lists
  (`draws?`: it pulled their index), never to a version alone, since a Mac
  app on the version may not draw them, and to a phone's turn whose list
  channel pulled it (M85 E4); a call, which draws nothing and is said, is
  told to say what changed; every other turn is told to write the list.
  """
  @spec checklist_line(String.t() | nil, boolean()) :: String.t()
  def checklist_line(channel, true) when channel in @app_channels do
    "A list you read or change is drawn under your reply, live: say in a sentence what " <>
      "changed and never repeat its items."
  end

  def checklist_line("voice", draws?) when is_boolean(draws?),
    do: "On a call, say what changed in a list; read its items aloud only when asked."

  def checklist_line(channel, draws?)
      when (is_binary(channel) or is_nil(channel)) and is_boolean(draws?),
      do:
        "No list is drawn here: when the owner asks to see a list, write it as a short checklist."

  @doc """
  The line about the owner's trips (M89 §04), which `Trips.Note.rules/3`
  carries on the owner's private turns while a trip exists, and the trip
  tools' answers on a turn that was not told it (C8). The drawn line goes to a
  turn on the Mac's chat or a phone whose connection draws trips (`draws?`: it
  pulled their index, `FermixCore.ReplyBlocks.drawn_types/4`); a call is told
  to say what changed and never to read a link; every other turn is told to
  write the days out, each placed stop linked.
  """
  @spec trip_line(String.t() | nil, boolean()) :: String.t()
  def trip_line(channel, true) when channel in @app_channels do
    "A trip you read or change is drawn under your reply, live: say in a sentence or two " <>
      "what changed and do not write its days out."
  end

  def trip_line("voice", draws?) when is_boolean(draws?) do
    "On a call, say what changed in a trip; read its days aloud only when asked, and never " <>
      "read a link aloud."
  end

  def trip_line(channel, draws?)
      when (is_binary(channel) or is_nil(channel)) and is_boolean(draws?) do
    "No trip is drawn here: write out the days that changed, a stop a line with its time, " <>
      "each placed stop linked; trip_read with as: \"share\" gives them in that form."
  end

  @doc """
  The line about the events a reply carries (EVENTS_DRAWN_AS_CARDS §04), for
  a turn on the Mac's chat or a phone whose connection draws them (`draws?`:
  it negotiated companion 8 or mobile 3, `FermixCore.ReplyBlocks.drawn_types/4`,
  the answer that also decides it is sent the `events` block), or nil:
  everywhere else nothing changes, and the reply states each event as words.
  A block carries at most `FermixCore.ReplyBlocks.max_events/0` events, the
  changed ones first, so the line says so, and has the reply say how many
  more there are: the rest are in neither the card nor the text otherwise.
  """
  @spec events_line(String.t() | nil, boolean()) :: String.t() | nil
  def events_line(channel, true) when channel in @app_channels do
    most = Integer.to_string(FermixCore.ReplyBlocks.max_events())

    "Events you store, change or list are drawn under your reply with their dates and " <>
      "reminders, at most #{most}, the ones you changed first and then the earliest: " <>
      "confirm in a sentence and do not write those out, and when there are more than " <>
      "#{most}, say how many more there are."
  end

  def events_line(channel, draws?)
      when (is_binary(channel) or is_nil(channel)) and is_boolean(draws?),
      do: nil

  @doc """
  The line about the answers a reply offers, for a turn that is offered
  `offer_replies` (`FermixCore.Tools.OfferReplies.advertise?/1`, which the
  turn runner asks: a turn on an app channel whose session's hello named
  `choices`). The tool's own description says when to offer them and how to
  write the reply; this line says only that they are drawn, and that most
  replies offer none, in one set of words for every app.
  """
  @spec choices_line() :: String.t()
  def choices_line do
    "Answers you offer with `offer_replies` are drawn under your reply for the owner to " <>
      "pick; most replies offer none."
  end

  defp group_line(chat_type) when chat_type in @group_chat_types do
    "- This is a shared chat: answer the person who asked, briefly addressing them, without lecturing the room."
  end

  defp group_line(_dm_or_unknown), do: nil
end
