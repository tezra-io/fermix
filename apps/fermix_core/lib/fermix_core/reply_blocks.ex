defmodule FermixCore.ReplyBlocks do
  @moduledoc """
  The records a reply can be drawn with (M72 §8): one owner for the place
  records a conversation's searches returned, and for the blocks a reply's
  text makes of them.

  The holder keeps, per conversation key, the places `place_search` handed the
  model (`put_places/3`), the lists `checklist_read` and `checklist_edit`
  read or changed (`put_checklists/3`, M85 §07) and the trips `trip_read` and
  `trip_edit` read or changed (`put_trips/3`, M89 §06), and the events the
  event tools returned (`put_events/3`), until the companion turn writer takes
  them for the reply it writes (`take/2`). A turn starts with none of them:
  what an earlier turn put and no reply took (a Live call's hand-off in the
  chat, a turn that ended with no reply, failed or was stopped) is dropped as
  the next turn in the conversation begins (`drop/2`, from
  `FermixCore.Agents.TurnRunner`), so a reply draws only its own turn's records.

  It is bounded whichever channel ran the search, each kind on its own so
  that no kind evicts another: a record expires 30 minutes after it was put,
  and a conversation keeps its newest 50 places, its newest 100 list touches
  and, apart from them, its newest 100 trip touches (a trip's lookups put a
  place each, up to 40 a call, and must not evict what the turn touched, M89
  C3). Its events are kept once each, in their last state with the turn's
  latest change, and only as far as a block can draw them: every event the
  turn changed (at most 50) and the eight listed ones a block would draw
  first, so a long agenda never evicts the turn's own changes. Expired
  records of every conversation are dropped on each call, so a conversation
  that never takes holds nothing past the window.

  `build/2` is pure. The link is the reference: it reads the links in a reply's
  text in order (a markdown link's target or a bare URL) and keeps the places
  whose `canonical_url` or `source_url` the text links, compared with scheme
  and host in lower case, without the fragment and without a trailing slash on
  the path. Places come in the order the text first links them, once each, at
  most ten, and a place with no usable coordinates is left out (it stays a link
  in the text). A place is a subset of the M31 record under its own names, as
  `priv/companion/protocol.schema.json` (`place`) exports it; an Apple Maps
  place carries its `apple_place_id` too, which a Mac opens it by (M72 §14.1).
  A reply that links none gets no block.

  `links/2` is the same reading's other half: the links a reply names that no
  block draws, which are the ones its link previews are made from.

  `checklists/1` is the other block (M85 §07): the lists the turn's list tools
  read or changed, in the order the turn first touched them, at most eight,
  each its id, its newest title and the ids of the rows the turn added or
  changed, none for a list it only read. Ids, never words: a client draws a
  list's rows as they stand now. `build/2` adds it after the places.

  `events/1` is the third (EVENTS_DRAWN_AS_CARDS §04): every event the turn's
  event tools returned, as each tool handed it over (`put_events/3`, the
  card `FermixCore.Temporal.Card` makes of its record), once each in its last
  state, the ones the turn changed first in the order it first changed them
  and the rest by date, at most eight. A receipt, not a live view: the card
  is the event as the reply left it. `build/2` adds it after the lists.

  `trips/1` is the fourth (M89 §06), the lists' block for the owner's trips:
  the trips the turn's trip tools read or changed, in first-touch order, at
  most four, each its id, its newest title and the ids of the rows the turn
  added or changed, none for a trip it only read. `build/2` adds it after the
  others, and a job's delivery keeps the lists, the events and the trips
  (`delivered/1`).

  Two more types are sent by name (below): `choices`, the two or three short
  answers a reply's question offers, and `email_drafts`, the email drafts a
  turn made, each with the engine's words for it. This module decides which
  sessions are sent them and cuts a row's text for its drafts.

  The chips are the answers `offer_replies` offered (`put_choices/3`), kept
  only as the newest set a conversation put, since a later call in the turn
  replaces the earlier one. `build/2` adds the `choices` block from them after
  every other block, and never under a reply whose text is empty or blank; a
  job's delivery never carries it. `check_choices/1` is the one rule a chip
  set is held to: the codec checks every `choices` block by it
  (`FermixCore.Companion.Protocol`), the tool refuses a call by it, and the
  holder keeps no set it refuses, so the three can never disagree.
  `unseen?/1` is the one rule for a character the owner cannot see, which a
  chip and an email draft's address are held to alike.

  The drafts are the ones `email_draft` made (`put_draft/3`), in call order,
  at most three a turn: a fourth is refused. `check_draft/1` is the one rule
  a draft is held to, `check_message/1` its half for the fields the model
  gives (the recipients, the subject and the body) and `address?/1` its rule
  for an address: the codec checks every `email_drafts` block by it, the tool
  refuses a call by it, and the holder keeps no draft it refuses. When a turn
  whose session draws drafts ends, `seal_drafts/2` takes the drafts it made, in
  one call, and keeps them as the one sealed set its reply is drawn with. Only
  the seal takes a draft no turn sealed: a reply's take leaves it, so a reply
  written while the turn runs (a command's answer, under a turn id of its own)
  never takes the turn's drafts, and what a failed or stopped turn left
  unsealed is dropped as the next turn begins (`drop/2`). The turn runner
  writes the drafts' words after the reply's sentence from the list the seal
  returns (`stored_text/2`), so the words a row is stored with and the block
  it is sealed with come from one source, and a draft put after the seal
  joins neither. `build/2` adds the `email_drafts` block from the newest sealed
  set, before the chips, and only under a text that ends with its words; it
  reads the links and judges the chips' blank rule by the reply's sentence,
  the text less those words. A job's delivery never carries drafts.

  ## Which blocks a session is sent, and which it draws

  `drawn_types/4` is the one answer to both. A block that is a snapshot of
  tool records (`places`, `events`) is drawn from the protocol version of the
  session's wire that brought it; a kept kind (`checklists`, the owner's
  lists, and `trips`, which came with companion 8 and mobile 3) is drawn by a
  session that pulled its index. A type added after companion 8 and mobile 3
  (`choices`, `email_drafts`) is sent by name: drawn and sent only to a
  session at companion 8 or mobile 3 or later whose hello named it (a Fermix
  app's `client_hello.draws`, a phone's `caps.phone.draws`), each list read
  by the one rule `hello_draws/1` and kept as `named_types/1` gives it. A
  session is sent the types it would draw with every kept kind pulled
  (`sent_types/3`), since a kept kind's block names ids a client pulls to
  draw, so a session is never told a type is drawn that it is not sent.
  `for_session/5` is the filter every row leaves by: a `text_done`, a `row`
  and each message of a `history_page` keep only the blocks their session is
  sent. A turn's message says what its session draws by the same answer, one
  stamp a type (`draws_stamps/1`, `draws_lists` for `checklists` and so on),
  which each channel copies off its session (`draws_stamps_in/1`).

  ## A row's text by reader

  A row with an `email_drafts` block is stored with the reply's sentence,
  then each draft's `text`, joined by a blank line (the drafts' words alone
  when the sentence is empty), so every reader that draws no card reads the
  drafts in words. `for_session/5` sends a session that is sent
  `email_drafts` the sentence alone (a `text_done`'s and a `row`'s `text`, a
  history message's `content`), cut by the block's own `text` values. A row
  whose text does not end with them is one the engine never writes: it is
  logged as an error and sent as to a session that draws no drafts, whole
  and without the block, never raised on, since a raise on a session's
  encode path would end its chat at every pull of that row. `links/2` reads
  such a row's links from the sentence alone.

  ## The place index

  Every place put is also indexed under its conversation for the same 30
  minutes, newest 120: two `trip_edit` calls of 40 lookups each and four
  searches of ten between them, so a link one call offered still resolves two
  calls later. `take/2` leaves the index alone: a trip's `place`
  given as a link a search in this conversation returned resolves through
  `place_by_url/3` a turn after the reply that showed it (M89 §04, C2), on a
  channel whose replies take the records as on one whose replies do not. The
  link is compared as `build/2` compares a reply's links, and the newest
  search names a link two searches returned.
  """

  use GenServer

  require Logger

  alias FermixCore.Capabilities.AccessGate

  @types ["places", "checklists", "events", "trips", "choices", "email_drafts"]
  # The version of each wire that brought a block type (M72 and M85 rode
  # every version as additive keys; events and trips came with companion 8
  # and mobile 3, the versions in which a row may carry more than two block
  # types), or `{:named, since}` for a type sent by name, only to a session
  # at `since` or later whose hello named it (a companion 7 or mobile 2 app
  # refuses a row with more than two blocks).
  @type_versions %{
    "places" => %{companion: 1, mobile: 1},
    "checklists" => %{companion: 1, mobile: 1},
    "events" => %{companion: 8, mobile: 3},
    "trips" => %{companion: 8, mobile: 3},
    "choices" => %{companion: {:named, 8}, mobile: {:named, 3}},
    "email_drafts" => %{companion: {:named, 8}, mobile: {:named, 3}}
  }
  @named_types Enum.filter(
                 @types,
                 &Enum.any?(Map.values(@type_versions[&1]), fn since ->
                   match?({:named, _}, since)
                 end)
               )
  # A hello's list of the types its session draws (`hello_draws/1`): the
  # engine reads this many entries, each a name as a block's type is.
  @max_hello_draws 32
  @draw_name ~r/\A[a-z][a-z0-9_]{0,31}\z/
  # The stamp a turn's message carries for each type its session draws
  # (`draws_stamps/1`), on both wires.
  @draws_stamps [
    draws_lists: "checklists",
    draws_events: "events",
    draws_trips: "trips",
    draws_choices: "choices",
    draws_email_drafts: "email_drafts"
  ]
  # The records a turn's last reply alone is built from (`before_last_reply/1`).
  @last_reply_records [:choices, :email_drafts]
  # The kept kinds, by the block that names them: drawn once their index is pulled.
  @kept_kinds %{"checklists" => :lists, "trips" => :trips}
  @wires [:companion, :mobile]
  # The server events a reply's blocks leave by, on both wires.
  @row_events ["text_done", "row", "history_page"]
  @max_places 10
  @max_checklists 8
  @max_events 8
  @max_trips 4
  # A character the owner cannot see (`unseen?/1`): a control, format,
  # private-use or separator character, and by name the ones of other
  # categories that draw nothing or a blank (a combining grapheme joiner,
  # Hangul fillers, Khmer inherent vowels, Mongolian selectors, the blank
  # Braille pattern, variation selectors, and the reserved invisible ones).
  # Never unassigned code points as such: which those are differs between
  # Unicode tables, and a phone's own check must answer as this one does.
  # Both wires' schemas name the same class (`choicesBlock`, `emailAddress`).
  @unseen_named ~S"\x{034F}\x{115F}\x{1160}\x{17B4}\x{17B5}\x{180B}-\x{180F}\x{2065}\x{2800}" <>
                  ~S"\x{3164}\x{FE00}-\x{FE0F}\x{FFA0}\x{FFF0}-\x{FFF8}\x{E0000}-\x{E0FFF}"
  @unseen Regex.compile!(~S"[\p{Cc}\p{Cf}\p{Co}\p{Z}" <> @unseen_named <> "]", "u")
  # A reply's chips: plain words a tap sends as they are. A chip is refused
  # for a character the owner cannot see (U+0020 aside, never at either end)
  # or a mark Markdown reads, for a link, as a command, and for the words of
  # an approval card's answer, so no question can look like a card.
  @min_choices 2
  @max_choices 3
  @max_choice_chars 32
  @max_choice_bytes 128
  @choice_marks ~r/[*_`~\[\]<>|#]/
  @choice_links ["://", "www."]
  # A reply's email drafts: an id as the engine mints it, the mailbox as the
  # plugin registry names a plugin with its name on one line, bare addresses
  # with no character the owner cannot see (`unseen?/1`), a subject of one
  # line, a body and the engine's words of plain text, each bounded in bytes.
  @max_drafts 3
  @draft_id ~r/\Adr_[0-9a-z]{10}\z/
  @mail_plugin ~r/\A[a-z][a-z0-9_]{0,63}\z/
  @max_mailbox_name_bytes 64
  @bare_address ~r/\A[^@<>,;"]+@[^@<>,;"]+\z/u
  @max_address_bytes 254
  @max_recipients 20
  @line_refused ~r/[\p{Cc}\p{Zl}\p{Zp}]/u
  @max_subject_bytes 250
  @plain_text_refused ~r/(?![\n\t])\p{Cc}/u
  @max_body_bytes 16_384
  # The engine's words for a draft at every field's maximum come to 32,380
  # bytes at most (`max_draft_text_bytes/0`); the bound is that rounded up to
  # 32 KiB.
  @max_draft_text_bytes 32_768
  # A row's sentence and its drafts' words are joined by a blank line.
  @drafts_separator "\n\n"
  @max_categories 5
  @max_records 50
  @max_touches 100
  # Far past the eight a block draws: a turn's own changes are kept whole.
  @max_changed_events 50
  # Two trip_edit calls of 40 lookups and four searches of ten between them.
  @max_indexed 120
  @ttl_ms 30 * 60 * 1_000

  # A link a reader clicks: a markdown link's target (the text between its
  # brackets may hold anything but a bracket), an autolink, or a bare URL. A
  # bare URL stops at a bracket or a parenthesis, so the markdown around one,
  # bold included, is never read as part of it.
  @link ~r{\[[^\]\n]*\]\((https?://[^\s)]+)[^)\n]*\)|<(https?://[^\s>]+)>|(https?://[^\s<>"'()\[\]]+)}iu
  @trailing_punctuation ~r/[.,;:!?*_~]+\z/u

  @typedoc "A conversation's key, as `FermixCore.Agents.ConversationKey` derives it."
  @type conversation_key :: FermixCore.Agents.ConversationKey.t()

  @typedoc "One block under a reply, string keyed as the wire carries it."
  @type block :: %{required(String.t()) => term()}

  @typedoc """
  A list a tool read or changed: its id and title, and the ids of the rows the
  call added or changed (none for a list it only read).
  """
  @type checklist_touch :: %{list_id: String.t(), title: String.t(), rows: [String.t()]}

  @typedoc """
  A trip a tool read or changed: its id and title, and the ids of the rows the
  call added or changed (none for a trip it only read).
  """
  @type trip_touch :: %{trip_id: String.t(), title: String.t(), rows: [String.t()]}

  @typedoc """
  An event an event tool returned, as the `events` block carries it
  (`FermixCore.Temporal.Card`), string keyed.
  """
  @type event_card :: %{required(String.t()) => term()}

  @typedoc "One email draft as an `email_drafts` block carries it, string keyed."
  @type draft :: %{required(String.t()) => term()}

  @typedoc """
  What the holder keeps: a place a search returned, a list or a trip a tool
  touched, an event, the answers `offer_replies` offered, a draft
  `email_draft` made, and the drafts a turn sealed for its reply.
  """
  @type record ::
          map()
          | {:checklist, checklist_touch()}
          | {:trip, trip_touch()}
          | {:event, event_card()}
          | {:choices, [String.t()]}
          | {:email_draft, draft()}
          | {:email_drafts, [draft()]}

  @typedoc """
  The rule a chip set breaks (`check_choices/1`): not two or three answers,
  an answer that is not UTF-8 text, an empty one, one past 32 characters or
  128 bytes, one with a character a chip never holds, a space at either end,
  a command, a link, an approval card's answer, or one equal to an earlier
  answer ignoring case.
  """
  @type choices_refusal ::
          :count
          | :not_text
          | {:empty
             | :too_long
             | :character
             | :edge_space
             | :command
             | :link
             | :card_answer
             | :same, String.t()}

  @typedoc """
  The rule a draft breaks (`check_draft/1`), by its field: an id not as the
  engine mints it, a mailbox not as the block names one, a recipient list
  with no address or more than 20, or the position of an address that is not
  bare, a subject or a body missing, empty, not UTF-8 text, too long or
  holding a character it never holds, no words of the engine's, a null
  anywhere, or no draft at all.
  """
  @type draft_refusal ::
          :not_a_draft
          | :null
          | {:draft_id | :from | :text, :invalid}
          | {:to | :cc | :bcc, :count | {:address, pos_integer()}}
          | {:subject | :body, :missing | :empty | :not_text | :too_long | :character}

  @typedoc "A session's wire: a Fermix app's companion socket, or a phone's mobile session."
  @type wire :: :companion | :mobile

  @typedoc "A kept kind a session pulls the index of: the owner's lists, or trips."
  @type kept_kind :: :lists | :trips

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc "The block types a reply may carry, one block of each at most."
  @spec types() :: [String.t()]
  def types, do: @types

  @doc "The most places one `places` block holds."
  @spec max_places() :: pos_integer()
  def max_places, do: @max_places

  @doc "The most lists one `checklists` block names."
  @spec max_checklists() :: pos_integer()
  def max_checklists, do: @max_checklists

  @doc "The most events one `events` block carries."
  @spec max_events() :: pos_integer()
  def max_events, do: @max_events

  @doc "The most trips one `trips` block names."
  @spec max_trips() :: pos_integer()
  def max_trips, do: @max_trips

  @doc "The most answers one `choices` block offers (it offers at least two)."
  @spec max_choices() :: pos_integer()
  def max_choices, do: @max_choices

  @doc "The most characters (code points) one chip of a `choices` block holds."
  @spec max_choice_chars() :: pos_integer()
  def max_choice_chars, do: @max_choice_chars

  @doc """
  Whether `choices` is a `choices` block's chips (`priv/mobile/PROTOCOL.md`):
  `:ok`, or the first rule a chip breaks, in order (`t:choices_refusal/0`).
  Two or three answers, each 1 to #{@max_choice_chars} characters and at most
  #{@max_choice_bytes} bytes of UTF-8, with no character the owner cannot see
  (`unseen?/1`) but U+0020, never at either end, none of the marks Markdown
  reads, not starting with `/`, no `://` or `www.` in any case, never the
  words of an approval card's answer in any case
  (`FermixCore.Capabilities.AccessGate.always_actions/0`), and no two equal
  ignoring case. The one rule: the codec, the tool and the holder all ask it
  (moduledoc). Any term is answered.
  """
  @spec check_choices(term()) :: :ok | {:error, choices_refusal()}
  def check_choices(choices)
      when is_list(choices) and length(choices) in @min_choices..@max_choices do
    with :ok <- first_refused_chip(choices), do: distinct_chips(choices)
  end

  def check_choices(_choices), do: {:error, :count}

  defp first_refused_chip(choices), do: Enum.find_value(choices, :ok, &chip_refusal/1)

  # The first rule one chip breaks, or nil: its text, then its words.
  defp chip_refusal(chip) when is_binary(chip) do
    cond do
      not String.valid?(chip) -> {:error, :not_text}
      chip == "" -> {:error, {:empty, chip}}
      chip_too_long?(chip) -> {:error, {:too_long, chip}}
      refused_character?(chip) -> {:error, {:character, chip}}
      edge_space?(chip) -> {:error, {:edge_space, chip}}
      true -> words_refusal(chip)
    end
  end

  defp chip_refusal(_chip), do: {:error, :not_text}

  # A command, a link, or an approval card's answer, or nil.
  defp words_refusal(chip) do
    cond do
      String.starts_with?(chip, "/") -> {:error, {:command, chip}}
      String.contains?(String.downcase(chip), @choice_links) -> {:error, {:link, chip}}
      card_answer?(chip) -> {:error, {:card_answer, chip}}
      true -> nil
    end
  end

  defp chip_too_long?(chip),
    do: byte_size(chip) > @max_choice_bytes or length(String.codepoints(chip)) > @max_choice_chars

  # One the owner cannot see, the ordinary space inside a chip aside, or a
  # mark Markdown reads.
  defp refused_character?(chip),
    do: unseen?(String.replace(chip, " ", "")) or Regex.match?(@choice_marks, chip)

  defp edge_space?(chip), do: String.starts_with?(chip, " ") or String.ends_with?(chip, " ")

  # The words on an approval card's buttons, which a tapped chip, the
  # owner's own message, must never read as.
  defp card_answer?(chip) do
    folded = String.downcase(chip)
    AccessGate.always_actions() |> Map.values() |> Enum.any?(&(String.downcase(&1) == folded))
  end

  @doc """
  Whether `text` holds a character the owner cannot see: one of general
  category Cc, Cf, Co or Z (control, format, private-use, and every space
  and separator, U+0020 among them), or, whatever its category, U+034F,
  U+115F–U+1160, U+17B4–U+17B5, U+180B–U+180F, U+2065, U+2800, U+3164,
  U+FE00–U+FE0F, U+FFA0, U+FFF0–U+FFF8 or U+E0000–U+E0FFF. A code point
  Unicode has not assigned is not one by that alone, since which those are
  changes with each checker's Unicode tables. The one rule a chip
  (`check_choices/1`, U+0020 inside it aside) and an email draft's address
  (`address?/1`, which the codec and `email_draft` share) are held to, which
  both wires' schemas state too. `text` is UTF-8: anything else raises `ArgumentError`.
  """
  @spec unseen?(String.t()) :: boolean()
  def unseen?(text) when is_binary(text) do
    if String.valid?(text),
      do: Regex.match?(@unseen, text),
      else: raise(ArgumentError, "not UTF-8 text: #{inspect(text)}")
  end

  # The first chip equal to an earlier one ignoring case, or `:ok`.
  defp distinct_chips(choices) do
    choices
    |> Enum.reduce_while(MapSet.new(), fn chip, seen ->
      folded = String.downcase(chip)

      if MapSet.member?(seen, folded),
        do: {:halt, {:error, {:same, chip}}},
        else: {:cont, MapSet.put(seen, folded)}
    end)
    |> case do
      {:error, _same} = refused -> refused
      %MapSet{} -> :ok
    end
  end

  @doc "The most drafts one `email_drafts` block carries, and one turn makes."
  @spec max_drafts() :: pos_integer()
  def max_drafts, do: @max_drafts

  @doc "The most addresses one recipient list of a draft holds."
  @spec max_recipients() :: pos_integer()
  def max_recipients, do: @max_recipients

  @doc "The most bytes a draft's subject holds."
  @spec max_subject_bytes() :: pos_integer()
  def max_subject_bytes, do: @max_subject_bytes

  @doc "The most bytes a draft's body holds."
  @spec max_body_bytes() :: pos_integer()
  def max_body_bytes, do: @max_body_bytes

  @doc "The most bytes a draft's mailbox name (`from.name`) holds."
  @spec max_mailbox_name_bytes() :: pos_integer()
  def max_mailbox_name_bytes, do: @max_mailbox_name_bytes

  @doc """
  The most bytes a draft's words (`text`) hold: 32 KiB, rounded up from the
  most `FermixCore.Tools.EmailDraft` composes, 32,380 bytes, for an AgentMail
  draft whose inbox is no bare address. That is its first line, `Email draft
  from ` (17), a #{@max_mailbox_name_bytes}-byte name and `, not sent` (10),
  91 in all; a blank line (2); the header, `- Inbox: ` (9) and a 254-byte
  inbox (`email_draft`'s bound), `- To: `, `- Cc: ` (6 each) and `- Bcc: `
  (7) each with #{@max_recipients} addresses of #{@max_address_bytes} bytes
  joined by `, ` (5,118 each), `- Subject: ` (11) and a
  #{@max_subject_bytes}-byte subject, and four line breaks, 15,901 in all; a
  blank line (2); and a #{@max_body_bytes}-byte body. A draft whose first
  line names a #{@max_address_bytes}-byte address (Gmail's, or an AgentMail
  inbox that is one) has no inbox line: ` (`, the address and `)` make its
  first line 348, its header 15,637, and its words 32,373 bytes.
  """
  @spec max_draft_text_bytes() :: pos_integer()
  def max_draft_text_bytes, do: @max_draft_text_bytes

  @doc """
  Whether `draft` is one draft of an `email_drafts` block
  (`priv/mobile/PROTOCOL.md`): `:ok`, or the first rule it breaks, field by
  field in this order (`t:draft_refusal/0`): `draft_id` (`dr_` and ten of
  `0-9a-z`), `from` (absent for a draft made with no mail plugin connected,
  or a plugin id, a display name by `mailbox_name?/1`, and an address only
  when it is one), the model's fields (`check_message/1`), the engine's
  words in `text` (nonempty UTF-8 of at most #{@max_draft_text_bytes} bytes,
  its only control characters line breaks and tabs, as a body's), and no
  null anywhere. The one rule: the codec, the tool and the holder all ask it
  (moduledoc). Any term is answered.
  """
  @spec check_draft(term()) :: :ok | {:error, draft_refusal()}
  def check_draft(%{} = draft) do
    with :ok <- check_draft_id(Map.get(draft, "draft_id")),
         :ok <- check_optional_from(draft),
         :ok <- check_message(draft),
         :ok <- check_text(Map.get(draft, "text")) do
      if has_null?(draft), do: {:error, :null}, else: :ok
    end
  end

  def check_draft(_draft), do: {:error, :not_a_draft}

  @doc """
  The half of `check_draft/1` for the fields a draft's maker gives: `to`,
  `cc` and `bcc`, each absent or 1 to #{@max_recipients} bare addresses
  (`address?/1`), `to` absent while the draft names no recipient yet;
  `subject`, nonempty UTF-8 of at most #{@max_subject_bytes} bytes on one
  line, with no control character; `body`, nonempty UTF-8 of at most
  #{@max_body_bytes} bytes, its only control characters line breaks and
  tabs. A subject and a body may hold a format character, an address may
  not. `:ok`, or the first rule broken, in that order; any other key is not
  read. Any term is answered.
  """
  @spec check_message(term()) :: :ok | {:error, draft_refusal()}
  def check_message(%{} = message) do
    with :ok <- check_optional_recipients(message, "to", :to),
         :ok <- check_optional_recipients(message, "cc", :cc),
         :ok <- check_optional_recipients(message, "bcc", :bcc),
         :ok <- check_words(Map.get(message, "subject"), :subject, @max_subject_bytes) do
      check_words(Map.get(message, "body"), :body, @max_body_bytes)
    end
  end

  def check_message(_message), do: {:error, :not_a_draft}

  @doc """
  Whether `address` is a bare address by a draft's rule: `local@domain`, one
  `@`, none of `< > , ; "`, no character the owner cannot see (`unseen?/1`, a
  space among them), at most #{@max_address_bytes} bytes of UTF-8. The one
  address rule: the codec checks a block's addresses by it
  (`check_draft/1`) and `email_draft` a call's. Any term is answered.
  """
  @spec address?(term()) :: boolean()
  def address?(address) when is_binary(address) do
    byte_size(address) <= @max_address_bytes and String.valid?(address) and
      Regex.match?(@bare_address, address) and not unseen?(address)
  end

  def address?(_address), do: false

  @doc """
  Whether `name` is a mailbox name a card's head line can show: nonempty
  UTF-8 of at most #{@max_mailbox_name_bytes} bytes on one line, with no
  control character and no line or paragraph separator, as a subject. Any
  term is answered.
  """
  @spec mailbox_name?(term()) :: boolean()
  def mailbox_name?(name) when is_binary(name) do
    name != "" and byte_size(name) <= @max_mailbox_name_bytes and String.valid?(name) and
      not Regex.match?(@line_refused, name)
  end

  def mailbox_name?(_name), do: false

  defp check_draft_id(id) do
    if is_binary(id) and Regex.match?(@draft_id, id),
      do: :ok,
      else: {:error, {:draft_id, :invalid}}
  end

  # A draft made with no mail plugin connected names no mailbox: the key is
  # absent, and a null in its place is refused as any other mailbox would be.
  defp check_optional_from(%{"from" => from}), do: check_from(from)
  defp check_optional_from(_draft), do: :ok

  # The mailbox: the mail plugin's id, its name, and its address when known.
  defp check_from(%{"plugin" => plugin, "name" => name} = from) when is_binary(plugin) do
    if Regex.match?(@mail_plugin, plugin) and mailbox_name?(name) and
         (not Map.has_key?(from, "address") or address?(from["address"])),
       do: :ok,
       else: {:error, {:from, :invalid}}
  end

  defp check_from(_from), do: {:error, {:from, :invalid}}

  defp check_optional_recipients(message, key, field) do
    if Map.has_key?(message, key), do: check_recipients(message, key, field), else: :ok
  end

  # One to twenty addresses, or the position of the first that is not bare.
  defp check_recipients(message, key, field) do
    case Map.get(message, key) do
      [_first | _more] = addresses when length(addresses) <= @max_recipients ->
        first_bad_address(addresses, field)

      _not_a_list ->
        {:error, {field, :count}}
    end
  end

  defp first_bad_address(addresses, field) do
    case Enum.find_index(addresses, &(not address?(&1))) do
      nil -> :ok
      index -> {:error, {field, {:address, index + 1}}}
    end
  end

  defp check_words(words, field, max_bytes) when is_binary(words) do
    cond do
      words == "" -> {:error, {field, :empty}}
      not String.valid?(words) -> {:error, {field, :not_text}}
      byte_size(words) > max_bytes -> {:error, {field, :too_long}}
      Regex.match?(refused_in(field), words) -> {:error, {field, :character}}
      true -> :ok
    end
  end

  defp check_words(_words, field, _max_bytes), do: {:error, {field, :missing}}

  defp refused_in(:subject), do: @line_refused
  defp refused_in(:body), do: @plain_text_refused

  defp check_text(text) do
    if is_binary(text) and text != "" and byte_size(text) <= @max_draft_text_bytes and
         String.valid?(text) and not Regex.match?(@plain_text_refused, text),
       do: :ok,
       else: {:error, {:text, :invalid}}
  end

  defp has_null?(%{} = map), do: Enum.any?(map, fn {_key, value} -> has_null?(value) end)
  defp has_null?(list) when is_list(list), do: Enum.any?(list, &has_null?/1)
  defp has_null?(value), do: is_nil(value)

  @doc """
  The text a reply whose turn made `drafts` is stored with: its `sentence`,
  then each draft's `text`, in order, joined by a blank line, or the drafts'
  words alone when the sentence is empty or blank; the sentence itself when
  the turn made none. Every reader that draws no card reads the drafts in
  these words, the model's next turn among them, and `for_session/5` cuts
  them off again for a session that draws the card (moduledoc).
  """
  @spec stored_text(String.t(), [draft()]) :: String.t()
  def stored_text(sentence, []) when is_binary(sentence), do: sentence

  def stored_text(sentence, [_first | _more] = drafts) when is_binary(sentence) do
    words = Enum.map_join(drafts, @drafts_separator, &Map.fetch!(&1, "text"))
    if String.trim(sentence) == "", do: words, else: sentence <> @drafts_separator <> words
  end

  @doc """
  The block types of `names`, the list a session's hello named, that are sent
  by name, in `types/0` order and once each: any other name, one this engine
  does not know or a type its version decides, is left out.
  """
  @spec named_types([String.t()]) :: [String.t()]
  def named_types(names) when is_list(names), do: Enum.filter(@named_types, &(&1 in names))

  @doc """
  The names a hello's list of the block types its session draws holds, as
  the engine reads them on both wires (a phone's `caps.phone.draws`, a
  Fermix app's `client_hello.draws`): its first `max_hello_draws/0` entries,
  each skipped that is not a string of a block type's form
  (`^[a-z][a-z0-9_]{0,31}$`), in order; `nil`, a hello that names none, reads
  as `[]`. A wire's codec refuses a hello whose list is not a list, so a
  later client that names more, or a name of a form this engine does not
  expect, keeps its chat. Which of them this engine sends by name is
  `named_types/1`.
  """
  @spec hello_draws([term()] | nil) :: [String.t()]
  def hello_draws(nil), do: []

  def hello_draws(names) when is_list(names),
    do: names |> Enum.take(@max_hello_draws) |> Enum.filter(&draw_name?/1)

  defp draw_name?(name), do: is_binary(name) and Regex.match?(@draw_name, name)

  @doc """
  How many entries of a hello's list of the block types its session draws
  the engine reads (`hello_draws/1`): #{@max_hello_draws}, the `maxItems`
  both wires' schemas give that list.
  """
  @spec max_hello_draws() :: pos_integer()
  def max_hello_draws, do: @max_hello_draws

  @doc """
  The stamps a turn's message carries for `drawn`, the types its session
  draws (`drawn_types/4`): `draws_lists` for `checklists`, `draws_events`,
  `draws_trips`, `draws_choices` and `draws_email_drafts` for the types they
  name, each `true`, and none for a type not drawn or for `places`, which
  every session draws. The one map from a type to its stamp, on both wires.
  """
  @spec draws_stamps([String.t()]) :: %{optional(atom()) => true}
  def draws_stamps(drawn) when is_list(drawn),
    do: for({stamp, type} <- @draws_stamps, type in drawn, into: %{}, do: {stamp, true})

  @doc """
  The stamps of `draws_stamps/1` that `request` carries as `true`, and no
  other key: what a channel copies off its session's queued request onto the
  turn's message, so a client's payload never says what it draws.
  """
  @spec draws_stamps_in(map()) :: %{optional(atom()) => true}
  def draws_stamps_in(request) when is_map(request),
    do: for({stamp, _type} <- @draws_stamps, request[stamp] == true, into: %{}, do: {stamp, true})

  @doc """
  The block types a session on `wire` at protocol `version` draws, in
  `types/0` order, with `pulled` the kept kinds whose index it pulled and
  `named` the types sent by name its hello named (`named_types/1`): each
  snapshot type its version carries, each kept kind it pulled whose type its
  version carries, and from companion 8 and mobile 3 each type it named
  (moduledoc). The one answer to what the model is told is drawn and,
  through `sent_types/3`, to what the session is sent. Raises
  `ArgumentError` on a name in `named` that is not sent by name.
  """
  @spec drawn_types(wire(), pos_integer(), [kept_kind()], [String.t()]) :: [String.t()]
  def drawn_types(wire, version, pulled, named)
      when wire in @wires and is_integer(version) and version > 0 and is_list(pulled) and
             is_list(named) do
    case Enum.reject(named, &(&1 in @named_types)) do
      [] -> Enum.filter(@types, &drawn?(@type_versions[&1][wire], &1, version, {pulled, named}))
      other -> raise ArgumentError, "not a block type sent by name: #{inspect(other)}"
    end
  end

  defp drawn?({:named, since}, type, version, {_pulled, named}),
    do: version >= since and type in named

  defp drawn?(since, type, version, {pulled, _named}) when is_integer(since),
    do: version >= since and pulled_kind?(type, pulled)

  defp pulled_kind?(type, pulled) do
    case Map.fetch(@kept_kinds, type) do
      {:ok, kind} -> kind in pulled
      :error -> true
    end
  end

  @doc """
  The block types a session on `wire` at protocol `version`, whose hello
  named `named`, is sent: the ones it would draw with every kept kind pulled
  (`drawn_types/4`), since a kept kind's block names what a client pulls to
  draw.
  """
  @spec sent_types(wire(), pos_integer(), [String.t()]) :: [String.t()]
  def sent_types(wire, version, named),
    do: drawn_types(wire, version, Map.values(@kept_kinds), named)

  @doc """
  Server event `type`'s `payload` as a session on `wire` at protocol
  `version`, whose hello named `named`, is sent it: a `text_done`'s and a
  `row`'s `blocks`, and each `history_page` message's, keep only the types
  `sent_types/3` names, and a row left with none has no `blocks` key; a row
  that keeps an `email_drafts` block is sent its sentence alone (moduledoc).
  Every other event is unchanged. This is the one filter a row leaves by,
  on both wires.
  """
  @spec for_session(String.t(), map(), wire(), pos_integer() | nil, [String.t()]) :: map()
  def for_session(type, payload, wire, version, named)
      when type in ["text_done", "row"] and is_map(payload) and is_integer(version),
      do: fit_row(payload, "text", sent_types(wire, version, named))

  def for_session("history_page", %{"messages" => messages} = payload, wire, version, named)
      when is_list(messages) and is_integer(version) do
    sent = sent_types(wire, version, named)
    %{payload | "messages" => Enum.map(messages, &fit_row(&1, "content", sent))}
  end

  def for_session(type, payload, wire, _version, named)
      when is_binary(type) and type not in @row_events and is_map(payload) and wire in @wires and
             is_list(named),
      do: payload

  # A row as a session is sent it: the blocks it is sent, and, when one of
  # them is `email_drafts`, the text at `key` cut to the sentence.
  defp fit_row(row, key, sent) do
    row = keep_sent(row, sent)

    case drafts_block(Map.get(row, "blocks", [])) do
      nil -> row
      block -> cut_drafts(row, key, block, sent)
    end
  end

  defp cut_drafts(row, key, block, sent) do
    case sentence(Map.get(row, key), block) do
      {:ok, sentence} ->
        Map.put(row, key, sentence)

      :mismatch ->
        Logger.error(
          "reply_blocks: row #{inspect(Map.get(row, "server_seq"))}'s text does not end " <>
            "with its email_drafts block's words; it is sent whole, without that block"
        )

        keep_sent(row, List.delete(sent, "email_drafts"))
    end
  end

  # A row's `blocks` the codec refuses are left for the codec to refuse.
  defp drafts_block(blocks) when is_list(blocks),
    do: Enum.find(blocks, &match?(%{"type" => "email_drafts"}, &1))

  defp drafts_block(_blocks), do: nil

  # The sentence a row's `text` holds before its drafts' words, or
  # `:mismatch` when the text does not end with them or the block is not
  # drafts with words.
  defp sentence(text, %{"drafts" => [_draft | _more] = drafts}) when is_binary(text) do
    if Enum.all?(drafts, &match?(%{"text" => words} when is_binary(words), &1)),
      do: drafts |> Enum.map_join(@drafts_separator, & &1["text"]) |> cut(text),
      else: :mismatch
  end

  defp sentence(_text, _block), do: :mismatch

  defp cut(words, words), do: {:ok, ""}

  defp cut(words, text) do
    ending = @drafts_separator <> words

    if String.ends_with?(text, ending),
      do: {:ok, binary_part(text, 0, byte_size(text) - byte_size(ending))},
      else: :mismatch
  end

  defp keep_sent(%{"blocks" => blocks} = row, sent) when is_list(blocks) do
    case Enum.filter(blocks, &(&1["type"] in sent)) do
      [] -> Map.delete(row, "blocks")
      kept -> %{row | "blocks" => kept}
    end
  end

  defp keep_sent(row, _sent), do: row

  @doc "The most categories one place carries."
  @spec max_categories() :: pos_integer()
  def max_categories, do: @max_categories

  @doc "The most place records a conversation keeps, newest kept."
  @spec max_records() :: pos_integer()
  def max_records, do: @max_records

  @doc "The most touches of one kept kind (lists, trips) a conversation keeps, newest kept."
  @spec max_touches() :: pos_integer()
  def max_touches, do: @max_touches

  @doc "The most places the place index keeps for a conversation, newest kept."
  @spec max_indexed() :: pos_integer()
  def max_indexed, do: @max_indexed

  @doc "How long a place record is kept after it was put, in milliseconds."
  @spec ttl_ms() :: pos_integer()
  def ttl_ms, do: @ttl_ms

  @doc """
  Keep `places`, the records a search handed the model, under the
  conversation it ran in, after the ones already kept.
  """
  @spec put_places(GenServer.server(), conversation_key(), [map()]) :: :ok
  def put_places(server \\ __MODULE__, conversation_key, places)
      when is_tuple(conversation_key) and tuple_size(conversation_key) == 3 and is_list(places) do
    GenServer.call(server, {:put, conversation_key, places})
  end

  @doc """
  Keep `touches`, the lists a list tool read or changed, under the
  conversation it ran in, after the records already kept.
  """
  @spec put_checklists(GenServer.server(), conversation_key(), [checklist_touch()]) :: :ok
  def put_checklists(server \\ __MODULE__, conversation_key, touches)
      when is_tuple(conversation_key) and tuple_size(conversation_key) == 3 and is_list(touches) do
    GenServer.call(server, {:put, conversation_key, Enum.map(touches, &checklist_record/1)})
  end

  defp checklist_record(%{list_id: id, title: title, rows: rows})
       when is_binary(id) and is_binary(title) and is_list(rows),
       do: {:checklist, %{list_id: id, title: title, rows: rows}}

  @doc """
  Keep `touches`, the trips a trip tool read or changed, under the
  conversation it ran in, after the records already kept.
  """
  @spec put_trips(GenServer.server(), conversation_key(), [trip_touch()]) :: :ok
  def put_trips(server \\ __MODULE__, conversation_key, touches)
      when is_tuple(conversation_key) and tuple_size(conversation_key) == 3 and is_list(touches) do
    GenServer.call(server, {:put, conversation_key, Enum.map(touches, &trip_record/1)})
  end

  defp trip_record(%{trip_id: id, title: title, rows: rows})
       when is_binary(id) and is_binary(title) and is_list(rows),
       do: {:trip, %{trip_id: id, title: title, rows: rows}}

  @doc """
  Keep `choices`, the answers `offer_replies` offered, under the conversation
  it ran in, in place of any set kept before: a conversation keeps its newest
  set alone. Raises `ArgumentError` on a set `check_choices/1` refuses, which
  the tool refuses first, so it is never kept.
  """
  @spec put_choices(GenServer.server(), conversation_key(), [String.t()]) :: :ok
  def put_choices(server \\ __MODULE__, conversation_key, choices)
      when is_tuple(conversation_key) and tuple_size(conversation_key) == 3 and is_list(choices) do
    case check_choices(choices) do
      :ok -> GenServer.call(server, {:put, conversation_key, [{:choices, choices}]})
      {:error, refusal} -> raise ArgumentError, "not a choices block's chips: #{inspect(refusal)}"
    end
  end

  @doc """
  Keep `draft`, one `email_draft` made, under the conversation it ran in,
  after the drafts kept before it: `{:ok, drafts}`, the drafts no turn
  sealed that the conversation now holds, in the order put, this one last
  (the turn's own: a seal takes them, and a turn's start drops what an
  earlier one left), read in the call that keeps it; or `{:error, :full}`
  when it already holds #{@max_drafts}, the most one reply carries, and
  nothing is kept. Raises `ArgumentError` on a draft `check_draft/1` refuses,
  which the tool refuses first, so it is never kept.
  """
  @spec put_draft(GenServer.server(), conversation_key(), draft()) ::
          {:ok, [draft(), ...]} | {:error, :full}
  def put_draft(server \\ __MODULE__, conversation_key, draft)
      when is_tuple(conversation_key) and tuple_size(conversation_key) == 3 and is_map(draft) do
    case check_draft(draft) do
      :ok -> GenServer.call(server, {:put_draft, conversation_key, draft})
      {:error, refusal} -> raise ArgumentError, "not an email draft: #{inspect(refusal)}"
    end
  end

  @doc """
  Seal the drafts the conversation's turn made: take its drafts no turn
  sealed, in the order they were put, and keep them as one sealed set, the
  one its reply's `email_drafts` block is built from (`build/2`), in place of
  any set sealed before; a turn that made none drops that earlier set, which
  a reply whose delivery failed left, so it never outlives the next turn.
  Returns that list, `[]` when there is none, for the
  turn to write their words from (`stored_text/2`): one call, so a draft put
  after it joins neither the words nor the block (moduledoc).
  """
  @spec seal_drafts(GenServer.server(), conversation_key()) :: [draft()]
  def seal_drafts(server \\ __MODULE__, conversation_key)
      when is_tuple(conversation_key) and tuple_size(conversation_key) == 3 do
    GenServer.call(server, {:seal_drafts, conversation_key})
  end

  @doc """
  Keep `cards`, the events an event tool returned (`FermixCore.Temporal.Card`),
  under the conversation it ran in, after the records already kept.
  """
  @spec put_events(GenServer.server(), conversation_key(), [event_card()]) :: :ok
  def put_events(server \\ __MODULE__, conversation_key, cards)
      when is_tuple(conversation_key) and tuple_size(conversation_key) == 3 and is_list(cards) do
    GenServer.call(server, {:put, conversation_key, Enum.map(cards, &event_record/1)})
  end

  defp event_record(%{"event_id" => id, "date" => date} = card)
       when is_binary(id) and is_binary(date),
       do: {:event, card}

  @doc """
  The conversation's live records, oldest first and its events once each after
  the rest, which the holder then forgets: every record but a draft no turn
  sealed yet, which is the turn's seal's alone (`seal_drafts/2`), so a reply
  written while the turn runs, a command's answer, never takes it from the
  turn (moduledoc).
  """
  @spec take(GenServer.server(), conversation_key()) :: [record()]
  def take(server \\ __MODULE__, conversation_key)
      when is_tuple(conversation_key) and tuple_size(conversation_key) == 3 do
    GenServer.call(server, {:take, conversation_key})
  end

  @doc """
  Forget every record of the conversation, its unsealed drafts too: what a
  turn begins by dropping of the earlier turns' (moduledoc). The place index
  stays, as a take leaves it.
  """
  @spec drop(GenServer.server(), conversation_key()) :: :ok
  def drop(server \\ __MODULE__, conversation_key)
      when is_tuple(conversation_key) and tuple_size(conversation_key) == 3 do
    GenServer.call(server, {:drop, conversation_key})
  end

  @doc """
  The newest place a search in the conversation put in the last 30 minutes
  whose `canonical_url` or `source_url` is `url`, compared as `build/2`
  compares a reply's links, or `:error`. A take leaves it (moduledoc).
  """
  @spec place_by_url(GenServer.server(), conversation_key(), String.t()) :: {:ok, map()} | :error
  def place_by_url(server \\ __MODULE__, conversation_key, url)
      when is_tuple(conversation_key) and tuple_size(conversation_key) == 3 and is_binary(url) do
    GenServer.call(server, {:place_by_url, conversation_key, url})
  end

  @doc """
  The blocks a reply's `text` makes of `records`: a `places` block with the
  places the text links, when it links any, then a `checklists` block with the
  lists the turn touched, when it touched any, then an `events` block with the
  events its event tools returned, when they returned any, then a `trips`
  block with the trips the turn touched, when it touched any, then an
  `email_drafts` block with the drafts the turn sealed (`seal_drafts/2`),
  when the text ends with their words, then a `choices` block with the newest
  answers `offer_replies` offered, when it offered any and the reply's
  sentence is not empty or blank. The links and the sentence are read from
  the text less its drafts' words. When two records name the same link, the
  later one (the newer search) is the one drawn.
  """
  @spec build(String.t(), [record()]) :: [block()]
  def build(text, records) when is_binary(text) and is_list(records) do
    {drafts, sentence} = sealed_drafts(text, records)
    index = records |> places() |> url_index()

    sentence
    |> read_links()
    |> Enum.flat_map(&linked_record(index, &1))
    |> Enum.flat_map(&place/1)
    |> Enum.uniq_by(&{&1["name"], &1["location"]})
    |> Enum.take(@max_places)
    |> places_block()
    |> Kernel.++(checklists(records))
    |> Kernel.++(events(records))
    |> Kernel.++(trips(records))
    |> Kernel.++(drafts)
    |> Kernel.++(choices(sentence, records))
  end

  @doc """
  `records` less those a turn's last reply alone is built from: the answers
  `offer_replies` offered, which answer the question that reply ends with,
  and the drafts the turn sealed, whose words the turn writes after that
  reply's sentence. A turn that holds several replies builds each one before
  its last from these (`FermixChannels.Companion.Turns`, M72 §8.4), so its
  chips are drawn once and no earlier reply is read against drafts' words it
  does not end with; its places, lists, events and trips are every reply's.
  """
  @spec before_last_reply([record()]) :: [record()]
  def before_last_reply(records) when is_list(records),
    do: Enum.reject(records, &last_reply_record?/1)

  defp last_reply_record?({kind, _value}) when kind in @last_reply_records, do: true
  defp last_reply_record?(_record), do: false

  # The newest set the turn sealed, as its block, and the reply's sentence:
  # the text less the drafts' words. A text that does not end with them is
  # one the engine never writes: it is logged and built as its text alone.
  defp sealed_drafts(text, records) do
    case Enum.filter(records, &match?({:email_drafts, _drafts}, &1)) do
      [] -> {[], text}
      sealed -> drafts_block_of(text, %{"type" => "email_drafts", "drafts" => newest(sealed)})
    end
  end

  defp newest(sealed) do
    {:email_drafts, drafts} = List.last(sealed)
    drafts
  end

  defp drafts_block_of(text, block) do
    case sentence(text, block) do
      {:ok, sentence} ->
        {[block], sentence}

      :mismatch ->
        Logger.error(
          "reply_blocks: a reply's text does not end with its sealed drafts' words; " <>
            "it is built without its email_drafts block"
        )

        {[], text}
    end
  end

  # The newest set offered, under a reply with words: a reply that reads as
  # nothing offers nothing to answer.
  defp choices(text, records) do
    newest =
      records
      |> Enum.filter(&match?({:choices, _chips}, &1))
      |> List.last()

    case {String.trim(text), newest} do
      {"", _newest} -> []
      {_words, nil} -> []
      {_words, {:choices, chips}} -> [%{"type" => "choices", "choices" => chips}]
    end
  end

  @doc """
  The blocks a job's delivery keeps of its run's `records`: the lists, the
  events and the trips, which need no link in the text, so a morning brief
  that read `event_list` draws its agenda. Places stay out: a delivery is not
  a reply whose links name them. Chips and drafts stay out too: a job's run
  has no app session of its own and is never offered `offer_replies` or
  `email_draft`.
  """
  @spec delivered([record()]) :: [block()]
  def delivered(records) when is_list(records),
    do: checklists(records) ++ events(records) ++ trips(records)

  @doc """
  The `events` block `records` make: `[]`, or one block carrying each event
  an event tool returned, once, in its last state, with the latest change the
  turn made to it: the events the turn changed first, in the order it first
  changed them, then the rest by date and time (an event with no time first
  on its day), at most #{@max_events}.
  """
  @spec events([record()]) :: [block()]
  def events(records) when is_list(records) do
    {changed, listed} =
      records
      |> Enum.flat_map(fn
        {:event, card} -> [{nil, card}]
        _other -> []
      end)
      |> fold_events()
      |> Enum.map(&elem(&1, 1))
      |> Enum.split_with(&changed?/1)

    (changed ++ Enum.sort_by(listed, &event_order/1))
    |> Enum.take(@max_events)
    |> events_block()
  end

  # Each event once, oldest first, each with what it was put with (the holder's
  # put time, or nothing): an event returned again keeps its place and takes
  # its newest state, and the latest change the turn made to it. An event
  # first only listed and changed later moves to where it was changed.
  defp fold_events(pairs), do: pairs |> Enum.reduce([], &merge_event/2) |> Enum.reverse()

  # Newest first while folding.
  defp merge_event({put_at, card}, merged) do
    case Enum.find_index(merged, fn {_at, kept} -> kept["event_id"] == card["event_id"] end) do
      nil ->
        [{put_at, card} | merged]

      index ->
        {_at, kept} = Enum.at(merged, index)
        newest = keep_change(card, kept)

        if changed?(kept) or not changed?(newest),
          do: List.replace_at(merged, index, {put_at, newest}),
          else: [{put_at, newest} | List.delete_at(merged, index)]
    end
  end

  defp changed?(card), do: Map.has_key?(card, "change")

  defp event_order(card), do: {card["date"], Map.get(card, "time", ""), card["event_id"]}

  defp keep_change(%{"change" => _change} = card, _kept), do: card

  defp keep_change(card, %{"change" => change}), do: Map.put(card, "change", change)
  defp keep_change(card, _kept), do: card

  defp events_block([]), do: []
  defp events_block(cards), do: [%{"type" => "events", "events" => cards}]

  @doc """
  The `checklists` block `records` make: `[]`, or one block naming each list a
  list tool touched, in first-touch order, at most #{@max_checklists}, with the
  rows every touch of it added or changed, in the order they were first named.
  """
  @spec checklists([record()]) :: [block()]
  def checklists(records) when is_list(records) do
    records
    |> Enum.flat_map(fn
      {:checklist, touch} -> [touch]
      _place -> []
    end)
    |> Enum.reduce([], &merge_touch/2)
    |> Enum.reverse()
    |> Enum.take(@max_checklists)
    |> checklists_block()
  end

  # Newest first while folding: a list touched again keeps its first place,
  # takes its newest title and adds the rows it had not named.
  defp merge_touch(touch, merged) do
    case Enum.find_index(merged, &(&1.list_id == touch.list_id)) do
      nil ->
        [touch | merged]

      index ->
        List.update_at(merged, index, fn kept ->
          %{kept | title: touch.title, rows: kept.rows ++ (touch.rows -- kept.rows)}
        end)
    end
  end

  @doc """
  The `trips` block `records` make: `[]`, or one block naming each trip a trip
  tool touched, in first-touch order, at most #{@max_trips}, with the rows every
  touch of it added or changed, in the order they were first named.
  """
  @spec trips([record()]) :: [block()]
  def trips(records) when is_list(records) do
    records
    |> Enum.flat_map(fn
      {:trip, touch} -> [touch]
      _other -> []
    end)
    |> Enum.reduce([], &merge_trip/2)
    |> Enum.reverse()
    |> Enum.take(@max_trips)
    |> trips_block()
  end

  # As a list's touches fold: a trip touched again keeps its first place,
  # takes its newest title and adds the rows it had not named.
  defp merge_trip(touch, merged) do
    case Enum.find_index(merged, &(&1.trip_id == touch.trip_id)) do
      nil ->
        [touch | merged]

      index ->
        List.update_at(merged, index, fn kept ->
          %{kept | title: touch.title, rows: kept.rows ++ (touch.rows -- kept.rows)}
        end)
    end
  end

  defp trips_block([]), do: []

  defp trips_block(trips) do
    [
      %{
        "type" => "trips",
        "trips" =>
          Enum.map(trips, &%{"trip_id" => &1.trip_id, "title" => &1.title, "rows" => &1.rows})
      }
    ]
  end

  defp checklists_block([]), do: []

  defp checklists_block(lists) do
    [
      %{
        "type" => "checklists",
        "lists" =>
          Enum.map(lists, &%{"list_id" => &1.list_id, "title" => &1.title, "rows" => &1.rows})
      }
    ]
  end

  @doc """
  The links a reply's `text` names, in order and once each, less the ones its
  `blocks` draw: a place's `canonical_url` or `source_url`, compared as
  `build/2` matches them. A place's card carries what its page would preview,
  and a listing page's picture is the listing's, so those are never fetched.
  A reply with an `email_drafts` block is read from its sentence alone, its
  drafts' words left out (moduledoc); one whose text does not end with them
  is logged as an error and read whole, as every reader is sent it.
  """
  @spec links(String.t(), [block()]) :: [String.t()]
  def links(text, blocks \\ []) when is_binary(text) and is_list(blocks) do
    drawn = blocks |> Enum.flat_map(&drawn_urls/1) |> Enum.flat_map(&url_key/1) |> MapSet.new()

    text
    |> previewed(drafts_block(blocks))
    |> read_links()
    |> Enum.uniq()
    |> Enum.reject(fn link -> link |> url_key() |> Enum.any?(&MapSet.member?(drawn, &1)) end)
  end

  defp previewed(text, nil), do: text

  defp previewed(text, block) do
    case sentence(text, block) do
      {:ok, sentence} ->
        sentence

      :mismatch ->
        Logger.error(
          "reply_blocks: a reply's text does not end with its email_drafts block's words; " <>
            "its link previews are read from the whole text"
        )

        text
    end
  end

  # `:clock` answers the time in milliseconds; a test injects its own.
  @impl true
  def init(opts) do
    case Keyword.get(opts, :clock, &monotonic_ms/0) do
      clock when is_function(clock, 0) -> {:ok, %{clock: clock, conversations: %{}, places: %{}}}
      other -> {:stop, {:invalid_clock, other}}
    end
  end

  @impl true
  def handle_call({:put, key, records}, _from, state) do
    now = state.clock.()
    stamped = Enum.map(records, &{now, &1})
    conversations = sweep(state.conversations, now)
    kept = bounded(Map.get(conversations, key, []) ++ stamped)
    places = index(sweep(state.places, now), key, Enum.filter(stamped, &place_record?/1))

    {:reply, :ok, %{state | conversations: Map.put(conversations, key, kept), places: places}}
  end

  # A turn's fourth draft is refused in the same call that reads the three,
  # and a kept one is answered with the drafts it joins, itself last, so two
  # calls of one step never both read as the turn's first.
  def handle_call({:put_draft, key, draft}, _from, state) do
    now = state.clock.()
    conversations = sweep(state.conversations, now)
    records = Map.get(conversations, key, [])
    held = for {_put_at, {:email_draft, kept}} <- records, do: kept

    if length(held) < @max_drafts do
      kept = bounded(records ++ [{now, {:email_draft, draft}}])

      {:reply, {:ok, held ++ [draft]},
       %{state | conversations: Map.put(conversations, key, kept)}}
    else
      {:reply, {:error, :full}, %{state | conversations: conversations}}
    end
  end

  def handle_call({:seal_drafts, key}, _from, state) do
    now = state.clock.()
    conversations = sweep(state.conversations, now)

    {loose, others} =
      conversations |> Map.get(key, []) |> Enum.split_with(&record_of?(&1, :email_draft))

    # A set sealed before is an earlier turn's, which its reply never took:
    # replaced, by this turn's drafts or by none.
    unsealed = Enum.reject(others, &record_of?(&1, :email_drafts))
    drafts = Enum.map(loose, fn {_put_at, {:email_draft, draft}} -> draft end)

    kept =
      if drafts == [], do: unsealed, else: bounded(unsealed ++ [{now, {:email_drafts, drafts}}])

    {:reply, drafts, %{state | conversations: Map.put(conversations, key, kept)}}
  end

  def handle_call({:take, key}, _from, state) do
    now = state.clock.()
    conversations = sweep(state.conversations, now)

    {loose, taken} =
      conversations |> Map.get(key, []) |> Enum.split_with(&record_of?(&1, :email_draft))

    state = %{state | conversations: Map.put(conversations, key, loose)}
    {:reply, Enum.map(taken, &elem(&1, 1)), %{state | places: sweep(state.places, now)}}
  end

  def handle_call({:drop, key}, _from, state) do
    now = state.clock.()
    conversations = Map.delete(sweep(state.conversations, now), key)
    {:reply, :ok, %{state | conversations: conversations, places: sweep(state.places, now)}}
  end

  def handle_call({:place_by_url, key, url}, _from, state) do
    places = sweep(state.places, state.clock.())

    found =
      places
      |> Map.get(key, [])
      |> Enum.map(&elem(&1, 1))
      |> url_index()
      |> linked_record(url)

    case found do
      [place] -> {:reply, {:ok, place}, %{state | places: places}}
      [] -> {:reply, :error, %{state | places: places}}
    end
  end

  # Each kind is bounded on its own: the places, the lists' touches and the
  # trips', each newest kept and where it was put among the rest, the newest
  # set of chips alone, the drafts no turn sealed as far as a turn makes them
  # and the newest sealed set alone, then the events, once each and only as
  # far as a block can draw them.
  defp bounded(records) do
    {events, others} = Enum.split_with(records, &event_record?/1)

    others
    |> keep_newest(&place_record?/1, @max_records)
    |> keep_newest(&record_of?(&1, :checklist), @max_touches)
    |> keep_newest(&record_of?(&1, :trip), @max_touches)
    |> keep_newest(&record_of?(&1, :choices), 1)
    |> keep_newest(&record_of?(&1, :email_draft), @max_drafts)
    |> keep_newest(&record_of?(&1, :email_drafts), 1)
    |> Kernel.++(kept_events(events))
  end

  # Every event the turn changed, in the order it first changed them, and the
  # listed ones a block would draw first (by date): a listed one changed later
  # moves among the changes, and the next listed one by date is kept already.
  defp kept_events(records) do
    {changed, listed} =
      records
      |> Enum.map(fn {put_at, {:event, card}} -> {put_at, card} end)
      |> fold_events()
      |> Enum.split_with(fn {_put_at, card} -> changed?(card) end)

    listed = listed |> Enum.sort_by(&event_order(elem(&1, 1))) |> Enum.take(@max_events)

    changed
    |> Enum.take(@max_changed_events)
    |> Kernel.++(listed)
    |> Enum.map(fn {put_at, card} -> {put_at, {:event, card}} end)
  end

  defp keep_newest(records, member?, max) do
    excess = Enum.count(records, member?) - max

    {kept, _left} =
      Enum.flat_map_reduce(records, excess, fn record, left ->
        if left > 0 and member?.(record), do: {[], left - 1}, else: {[record], left}
      end)

    kept
  end

  defp record_of?({_put_at, {kind, _record}}, kind), do: true
  defp record_of?({_put_at, _record}, _kind), do: false

  defp event_record?(stamped), do: record_of?(stamped, :event)

  defp place_record?({_put_at, record}), do: is_map(record)

  defp index(places, _key, []), do: places

  defp index(places, key, stamped),
    do: Map.put(places, key, Enum.take(Map.get(places, key, []) ++ stamped, -@max_indexed))

  defp sweep(conversations, now) do
    conversations
    |> Enum.map(fn {key, records} -> {key, Enum.filter(records, &live?(&1, now))} end)
    |> Enum.reject(fn {_key, records} -> records == [] end)
    |> Map.new()
  end

  defp live?({put_at, _place}, now), do: now - put_at < @ttl_ms

  defp monotonic_ms, do: System.monotonic_time(:millisecond)

  # -- building --------------------------------------------------------------

  defp places(records), do: Enum.filter(records, &is_map/1)

  defp drawn_urls(%{"type" => "places", "places" => places}),
    do: Enum.flat_map(places, &[&1["canonical_url"], &1["source_url"]])

  defp drawn_urls(_block), do: []

  defp read_links(text) do
    @link
    |> Regex.scan(text, capture: :all_but_first)
    |> Enum.map(&link/1)
  end

  defp link([markdown]), do: markdown
  defp link(["", autolink]), do: autolink
  defp link(["", "", bare]), do: String.replace(bare, @trailing_punctuation, "")

  # Later records overwrite earlier ones, so the newest search names the link.
  defp url_index(records) do
    Enum.reduce(records, %{}, fn record, index ->
      record
      |> Map.take([:canonical_url, :source_url])
      |> Map.values()
      |> Enum.flat_map(&url_key/1)
      |> Enum.reduce(index, &Map.put(&2, &1, record))
    end)
  end

  defp linked_record(index, url) do
    case url_key(url) do
      [key] -> index |> Map.get(key) |> List.wrap()
      [] -> []
    end
  end

  defp url_key(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host} = uri} when is_binary(scheme) and is_binary(host) ->
        [
          {String.downcase(scheme), uri.userinfo, String.downcase(host), uri.port,
           path_key(uri.path), uri.query}
        ]

      _invalid ->
        []
    end
  end

  defp url_key(_url), do: []

  defp path_key(nil), do: ""
  defp path_key(path), do: String.replace_suffix(path, "/", "")

  defp places_block([]), do: []
  defp places_block(places), do: [%{"type" => "places", "places" => places}]

  # A place's card: its name and coordinates, then each fact the source gave.
  defp place(%{name: name} = record) when is_binary(name) and name != "" do
    case location(Map.get(record, :location)) do
      {:ok, location} -> [card(record, name, location)]
      :error -> []
    end
  end

  defp place(_record), do: []

  defp card(record, name, location) do
    %{"name" => name, "location" => location}
    |> put_text("canonical_url", Map.get(record, :canonical_url))
    |> put_text("source_url", Map.get(record, :source_url))
    |> put_text("apple_place_id", Map.get(record, :apple_place_id))
    |> put_text("address", Map.get(record, :address))
    |> put_present("rating", rating(Map.get(record, :rating)))
    |> put_text("price_range", Map.get(record, :price_range))
    |> put_present("categories", categories(Map.get(record, :categories)))
    |> put_present("opening_hours", hours(Map.get(record, :opening_hours)))
    |> put_present("distance", distance(Map.get(record, :distance)))
  end

  defp location(%{latitude: latitude, longitude: longitude})
       when is_number(latitude) and latitude >= -90 and latitude <= 90 and
              is_number(longitude) and longitude >= -180 and longitude <= 180,
       do: {:ok, %{"latitude" => latitude, "longitude" => longitude}}

  defp location(_location), do: :error

  defp rating(rating) when is_map(rating) do
    %{}
    |> put_number("value", Map.get(rating, :value))
    |> put_number("best", Map.get(rating, :best))
    |> put_number("count", Map.get(rating, :count))
    |> nil_when_empty()
  end

  defp rating(_rating), do: nil

  defp categories(categories) when is_list(categories) do
    case categories |> Enum.filter(&(is_binary(&1) and &1 != "")) |> Enum.take(@max_categories) do
      [] -> nil
      kept -> kept
    end
  end

  defp categories(_categories), do: nil

  # Today's hours only, as the source wrote them; the other days stay out.
  defp hours(%{current_day: current_day}) when is_binary(current_day) and current_day != "",
    do: %{"current_day" => current_day}

  defp hours(_hours), do: nil

  # A distance means nothing without its units, so it needs both.
  defp distance(%{value: value, units: units})
       when is_number(value) and is_binary(units) and units != "",
       do: %{"value" => value, "units" => units}

  defp distance(_distance), do: nil

  defp put_text(map, key, value) when is_binary(value) and value != "",
    do: Map.put(map, key, value)

  defp put_text(map, _key, _value), do: map

  defp put_number(map, key, value) when is_number(value), do: Map.put(map, key, value)
  defp put_number(map, _key, _value), do: map

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp nil_when_empty(map) when map_size(map) == 0, do: nil
  defp nil_when_empty(map), do: map
end
