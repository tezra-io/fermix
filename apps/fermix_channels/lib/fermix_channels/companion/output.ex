defmodule FermixChannels.Companion.Output do
  @moduledoc """
  What a chat turn writes and says, shared by the two companion transports'
  channel adapters (`Channels.Mobile` and `Channels.Companion`).

  It owns the timeline rows a reply becomes (a request's outputs fenced by its
  attempt, a proactive delivery deduplicated by its key, or a plain append),
  the settlement of the request that asked for them, the logical chat events
  (`%{"t" => type, ...}`) a turn produces, and the exported shape of a row that
  history pages and `row` events carry. Each transport frames those events in
  its own envelope and fans them out its own way; nothing here does I/O beyond
  the store it is handed.

  An absent optional field is an absent key, never an explicit null.
  """

  alias FermixCore.Companion.Protocol
  alias FermixCore.Text

  @sandbox_ttl_s 60
  @soul_ttl_s 300
  @approval_kinds [:sandbox, :soul, :job_change, :skill]
  # A failure reason or a tool's result can be any term, and an event header is
  # capped: its text is cut to these many bytes. Every error message of both
  # wires takes the first bound (`error_message/1`).
  @max_error_message_bytes 512
  @max_tool_detail_bytes 512
  # What the row that answered a card keeps of its text and of its detail,
  # each: a card's own are bounded where they are made, a stored one here.
  @max_answered_bytes 8_192
  # What is left of "Approve with `/confirm TOKEN` (expires in 60s)."
  # (`RequestDirectoryAccess.approval_line/5`) once its command is scrubbed.
  @emptied_approve_line ~r/Approve with `` \(expires in ([^)\n]*)\)\./

  @typedoc "A `FermixCore.Companion.Timeline`-shaped store module."
  @type store :: module()
  @type event :: %{required(String.t()) => term()}
  @type persisted :: {:ok, {:created | :existing, map()}} | {:error, term()}

  @typedoc """
  The approval card a gateway approval becomes. `approval_id`, `detail` and
  `ttl_s` are optional; the kind picks the command routes and the default ttl.
  A heal's proposal for a job (`:job_change`, M106 §8, `Jobs.HealCard`) names
  its own `ttl_s`, what is left of its seven days, and its `lines`, which are
  its text; its `token` is the heal's id, which routes it. A skill proposal
  (`:skill`, `SkillCuration.AppCard`) names its `ttl_s` and its `lines` too;
  its `token` is the proposal's, which the skills command takes.
  """
  @type approval_spec :: %{
          required(:kind) => approval_kind(),
          required(:text) => String.t(),
          required(:token) => String.t(),
          optional(:approval_id) => String.t(),
          optional(:detail) => String.t() | nil,
          optional(:ttl_s) => pos_integer(),
          optional(:lines) => [String.t()],
          optional(atom()) => term()
        }

  @typedoc "The kinds of approval card the apps are sent."
  @type approval_kind :: :sandbox | :soul | :job_change | :skill

  @doc "Stable opaque identifier shared by an approval and its resolution."
  @spec approval_id(approval_kind(), String.t()) :: String.t()
  def approval_id(kind, token)
      when kind in @approval_kinds and is_binary(token) and token != "" do
    digest = :crypto.hash(:sha256, "#{kind}:#{token}")
    "#{kind}-" <> Base.url_encode64(digest, padding: false)
  end

  @doc "A turn began answering `in_reply_to`."
  @spec turn_started(String.t(), String.t(), String.t()) :: event()
  def turn_started(profile_id, turn_id, in_reply_to) do
    %{
      "t" => "turn_started",
      "profile_id" => profile_id,
      "turn_id" => turn_id,
      "in_reply_to" => in_reply_to
    }
  end

  @doc "One streamed piece of a turn's reply."
  @spec text_delta(String.t(), String.t()) :: event()
  def text_delta(turn_id, text), do: %{"t" => "text_delta", "turn_id" => turn_id, "text" => text}

  @doc """
  A reply's canonical text, at the timeline row `row` that stores it: the
  row's `server_seq`, its time as `ts` (`row_ts/1`, what its history message
  carries), the row's `blocks` (M72) when it has any, and the card it only
  echoes (`echoes_approval`) when it names one.
  """
  @spec text_done(String.t(), map(), String.t(), [map()]) :: event()
  def text_done(turn_id, %{server_seq: seq, created_at: %DateTime{}} = row, text, blocks \\ [])
      when is_integer(seq) and seq > 0 and is_list(blocks) do
    %{
      "t" => "text_done",
      "turn_id" => turn_id,
      "server_seq" => seq,
      "text" => text,
      "ts" => row_ts(row)
    }
    |> maybe_put("blocks", present_list(blocks))
    |> maybe_put("echoes_approval", echoed_approval(Map.get(row, :metadata)))
  end

  @doc "One tool-lifecycle event of a turn's activity feed."
  @spec tool_event(String.t(), term()) :: event()
  def tool_event(turn_id, {:tool_start, tool}),
    do: %{"t" => "tool_event", "turn_id" => turn_id, "tool" => tool, "phase" => "start"}

  def tool_event(turn_id, {:tool_finish, tool, detail}),
    do: %{
      "t" => "tool_event",
      "turn_id" => turn_id,
      "tool" => tool,
      "phase" => "stop",
      "detail" => detail |> inspect() |> Text.truncate_utf8(@max_tool_detail_bytes)
    }

  def tool_event(turn_id, event),
    do: %{
      "t" => "tool_event",
      "turn_id" => turn_id,
      "tool" => "unknown",
      "phase" => "stop",
      "detail" => event |> inspect() |> Text.truncate_utf8(@max_tool_detail_bytes)
    }

  @doc """
  A tool's start as the Mac's socket carries it (companion protocol 6): the
  shared `tool_event` with `activity`, the engine's sentence for the step
  (`FermixCore.Capabilities.Activity`), which the phone's wire does not carry.
  """
  @spec tool_start(String.t(), String.t(), String.t()) :: event()
  def tool_start(turn_id, tool, activity) when is_binary(activity) and activity != "",
    do: turn_id |> tool_event({:tool_start, tool}) |> Map.put("activity", activity)

  @doc """
  The model's summary of one step of a turn's reasoning (companion protocol
  6), as the provider wrote it, trimmed and cut on a character to the wire's
  bound. Live-only, like a delta: it is never stored.
  """
  @spec reasoning(String.t(), String.t()) :: event()
  def reasoning(turn_id, summary) when is_binary(turn_id) and is_binary(summary) do
    text = summary |> String.trim() |> Text.truncate_utf8(Protocol.max_reasoning_bytes())
    %{"t" => "reasoning", "turn_id" => turn_id, "text" => text}
  end

  @doc """
  A completed turn's ending, for the connections that streamed it: every
  phone turn's, after the rows it wrote (mobile protocol 2), and a Mac turn's
  that wrote no reply (companion protocol 2, M56 §4.4).
  """
  @spec turn_done(String.t()) :: event()
  def turn_done(turn_id) when is_binary(turn_id) and turn_id != "",
    do: %{"t" => "turn_done", "turn_id" => turn_id}

  @doc "A turn's terminal failure, `cancelled` included."
  @spec turn_error(String.t(), term()) :: event()
  def turn_error(turn_id, reason),
    do: %{
      "t" => "turn_error",
      "turn_id" => turn_id,
      "code" => error_code(reason),
      "message" => turn_error_message(reason)
    }

  @doc """
  A failure reason as the `message` of an error on either wire: its shallow
  inspection, cut to 512 bytes, never inside a UTF-8 code point. A reason can
  carry an exception and its stacktrace, so the event that reports it can
  always be written.
  """
  @spec error_message(term()) :: String.t()
  def error_message(reason) do
    reason
    |> inspect(limit: 5, printable_limit: 256)
    |> Text.truncate_utf8(@max_error_message_bytes)
  end

  @doc """
  The `row` event that announces one timeline row as it is written, in the
  phone's shape: the row's history message (`timeline_message/1`), its text as
  `text`, and the profile, so a phone renders a row it did not write as a
  history page gives it. `Companion.Fanout` gives the Mac's wire only the
  fields its own `row` has.
  """
  @spec row(String.t(), map()) :: event()
  def row(profile_id, row) when is_binary(profile_id) and is_map(row) do
    {:ok, %{"content" => text} = message} = timeline_message(row)

    message
    |> Map.delete("content")
    |> Map.merge(%{"t" => "row", "profile_id" => profile_id, "text" => text})
  end

  @doc """
  A row already written changed: its text (a voice note's transcript replaced
  it), its media refs, or its link previews (companion protocol 3). It carries
  none of it; a client that holds the row reads it again.
  """
  @spec row_updated(String.t(), pos_integer()) :: event()
  def row_updated(profile_id, server_seq)
      when is_binary(profile_id) and is_integer(server_seq) and server_seq > 0,
      do: %{"t" => "row_updated", "profile_id" => profile_id, "server_seq" => server_seq}

  @doc """
  The exported shape of one timeline row, a history page's message. Internal
  columns never ship, so a column added later can never leak to a client, and
  `ts` is always there. A row's link previews ship as the cards `link_preview`
  sent, the image and icon as their refs, and its blocks (M72) as they were
  stored. The card a reply only echoes, which its metadata stores
  (`persist_text/4`), ships beside the metadata as `echoes_approval`, never
  inside it, and so does the card the user's row answered, as
  `answers_approval` (`answered_approval/3`).
  Nothing ships as an explicit null.
  """
  @spec timeline_message(map()) :: {:ok, map()} | {:error, term()}
  def timeline_message(
        %{server_seq: seq, role: role, content: content, created_at: %DateTime{}} = row
      )
      when is_integer(seq) and seq > 0 and is_binary(role) and is_binary(content) do
    metadata = Map.get(row, :metadata)

    message =
      %{
        "server_seq" => seq,
        "role" => role,
        "content" => content,
        "ts" => row_ts(row),
        "media_refs" => Map.get(row, :media_refs) || []
      }
      |> maybe_put("kind", Map.get(row, :kind))
      |> maybe_put("client_msg_id", Map.get(row, :client_msg_id))
      |> maybe_put("in_reply_to", Map.get(row, :in_reply_to))
      |> maybe_put("metadata", metadata |> without_approvals() |> present_metadata())
      |> maybe_put("link_previews", preview_cards(Map.get(row, :link_previews)))
      |> maybe_put("blocks", present_list(Map.get(row, :blocks)))
      |> maybe_put("echoes_approval", echoed_approval(metadata))
      |> maybe_put("answers_approval", kept_answer(metadata))

    {:ok, message}
  end

  def timeline_message(row), do: {:error, {:invalid_timeline_row, Map.get(row, :server_seq)}}

  # A row's time on the wire, RFC 3339 in UTC, from the time the timeline
  # stored with it: one form for a history message, a `row` and a `text_done`.
  defp row_ts(%{created_at: %DateTime{} = created_at}), do: DateTime.to_iso8601(created_at)

  @doc """
  An owner-approval card with its exact approve and deny command routes. The
  routes, and the token wherever else it stands, are scrubbed from the display
  text, which names them for a chat that has no buttons. A
  card whose `actions` name Always allow (a question waiting in its call
  that offers it, `Capabilities.AccessGate.ask_in_call/4`) carries that
  answer's route too, as `always_command`, so an app draws all three as
  buttons; any other card carries no such field.
  """
  @spec approval(approval_spec()) :: event()
  def approval(%{kind: kind, text: text, token: token} = spec)
      when kind in @approval_kinds and is_binary(text) and is_binary(token) do
    {approve, deny, ttl} = approval_routes(kind, token)
    always = always_route(spec)

    clean_text =
      [approve, deny, always]
      |> Enum.reject(&is_nil/1)
      |> Enum.reduce(shown_text(spec), &scrub(&2, &1))
      |> scrub(token)
      |> String.replace(@emptied_approve_line, "Expires in \\1.")
      |> String.trim()

    %{
      "t" => "approval",
      "approval_id" => Map.get(spec, :approval_id, approval_id(kind, token)),
      "kind" => Atom.to_string(kind),
      "text" => clean_text,
      "token" => token,
      "ttl_s" => ttl_s(spec, ttl),
      "approve_command" => approve,
      "deny_command" => deny
    }
    |> maybe_put("always_command", always)
    |> maybe_put("detail", Map.get(spec, :detail))
  end

  @doc """
  The card `card` (`approval/1`) as the user's row that answered it keeps it,
  once it ended as `outcome`: what was asked and how it ended, `always` when
  the answer was Always allow, and neither the token nor the last paragraph
  that said how to answer, or until when
  (`Protocol.validate_answered_approval/1`).
  """
  @spec answered_approval(event(), String.t(), boolean()) :: map()
  def answered_approval(%{"t" => "approval"} = card, outcome, always? \\ false)
      when is_binary(outcome) and is_boolean(always?) do
    %{
      "approval_id" => card["approval_id"],
      "kind" => card["kind"],
      "text" => card |> asked() |> Text.truncate_utf8(@max_answered_bytes),
      "outcome" => outcome
    }
    |> maybe_put("detail", bounded_detail(card["detail"]))
    |> maybe_put("always", if(always?, do: true))
  end

  # A question that offers Always allow ends with the sentence on that answer
  # (`AccessGate.always_card_lines/1`); any other prompt with the line that
  # says how long it waits (`RequestDirectoryAccess.approval_line/5`, as
  # `approval/1` leaves it), where it has one.
  defp asked(%{"always_command" => _route, "text" => text}),
    do: String.replace(text, ~r/\n\n[^\n]*\z/, "")

  defp asked(%{"text" => text}), do: String.replace(text, ~r/\n\nExpires in [^\n]*\z/, "")

  defp bounded_detail(detail) when is_binary(detail) and detail != "",
    do: Text.truncate_utf8(detail, @max_answered_bytes)

  defp bounded_detail(_none), do: nil

  @doc "How an approval ended."
  @spec approval_resolved(approval_kind(), String.t(), atom()) :: event()
  def approval_resolved(kind, token, outcome) when is_atom(outcome) do
    %{
      "t" => "approval_resolved",
      "approval_id" => approval_id(kind, token),
      "outcome" => Atom.to_string(outcome)
    }
  end

  @doc """
  Persist one reply text. `attrs` names what the text answers: a request's
  `:in_reply_to` and `:attempt` make it that attempt's output, keyed by the
  text's digest; a `:proactive_key` (with an optional `:proactive_part_id`)
  makes it a deduplicated proactive delivery; neither makes it a plain row.
  The row's metadata carries the `:turn_id` that wrote it, a Live call's
  `:call` map (M56 §6), already validated by its writer, and the `:origin` of
  a scheduled job's or a cue's message (`persist_output/5`), each when given,
  and `:echoes_approval`, the `approval_id` of the card a reply only repeats
  the end of (`FermixCore.Reply.approval_echo/0`), which `timeline_message/1`
  ships beside the metadata; a non-empty `:blocks` (M72,
  `FermixCore.ReplyBlocks.build/2`) is stored with the row in the same write.
  """
  @spec persist_text(store(), String.t(), String.t(), map()) :: persisted()
  def persist_text(store, profile_id, text, attrs) when is_binary(text) and is_map(attrs) do
    persist_output(store, profile_id, text_timeline_attrs(text, attrs), attrs, text_key(text))
  end

  @doc """
  Persist one reply part under an explicit output key; the router behind
  `persist_text/4`, also used for media parts. An `:origin` in `attrs` (where
  a scheduled job's or a cue's message came from, its row's
  `metadata.origin`) is checked first against
  `Protocol.validate_origin_metadata/1`: one outside that shape writes
  nothing, and so does an `:echoes_approval` that is not a card's id.
  """
  @spec persist_output(store(), String.t(), map(), map(), String.t()) :: persisted()
  def persist_output(store, profile_id, timeline_attrs, attrs, output_key) do
    with :ok <- validate_origin(value(attrs, :origin)),
         :ok <- validate_echo(value(attrs, :echoes_approval)) do
      route_output(store, profile_id, timeline_attrs, attrs, output_key)
    end
  end

  @doc """
  The metadata a picture or file a delivery sends stores with its row: the
  `origin` of a scheduled job's or a cue's message, or none.
  """
  @spec media_metadata(map()) :: map() | nil
  def media_metadata(attrs) when is_map(attrs) do
    case value(attrs, :origin) do
      nil -> nil
      origin -> %{"origin" => origin}
    end
  end

  defp validate_origin(nil), do: :ok
  defp validate_origin(origin), do: Protocol.validate_origin_metadata(origin)

  defp validate_echo(nil), do: :ok
  defp validate_echo(approval_id) when is_binary(approval_id) and approval_id != "", do: :ok
  defp validate_echo(_approval_id), do: {:error, {:invalid_field, "echoes_approval"}}

  defp route_output(store, profile_id, timeline_attrs, attrs, output_key) do
    cond do
      client_output?(attrs) ->
        store.append_client_output(
          profile_id,
          value(attrs, :in_reply_to),
          value(attrs, :attempt),
          output_key,
          Map.delete(timeline_attrs, :role),
          []
        )

      proactive_key = value(attrs, :proactive_key) ->
        proactive_key = proactive_output_key(proactive_key, attrs)
        store.append_proactive(profile_id, proactive_key, timeline_attrs, [])

      true ->
        case store.append(profile_id, timeline_attrs, []) do
          {:ok, row} -> {:ok, {:created, row}}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  @doc """
  Persist a request's authoritative final text and complete the request in the
  same transaction.
  """
  @spec persist_final_text(store(), String.t(), map(), String.t()) :: persisted()
  def persist_final_text(
        store,
        profile_id,
        %{in_reply_to: client_id, attempt: attempt} = attrs,
        text
      ) do
    store.append_client_response(
      profile_id,
      client_id,
      attempt,
      text |> text_timeline_attrs(attrs) |> Map.delete(:role),
      []
    )
  end

  @doc """
  Complete a request after its last output. A request the store no longer has
  was settled already, which is not an error here.
  """
  @spec complete_request(store(), String.t(), String.t(), non_neg_integer()) ::
          {:ok, map()} | :ok | {:error, term()}
  def complete_request(store, profile_id, client_id, attempt) do
    case store.complete_client_request(profile_id, client_id, attempt, %{}, []) do
      {:ok, request} -> {:ok, request}
      {:error, :not_found} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  @doc "Settle a request as failed, recording why."
  @spec fail_request(store(), String.t(), String.t(), non_neg_integer(), term()) ::
          :ok | {:error, term()}
  def fail_request(store, profile_id, client_id, attempt, reason) do
    case store.fail_client_request(profile_id, client_id, attempt, %{error: inspect(reason)}, []) do
      {:ok, _request} -> :ok
      {:error, :not_found} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp text_timeline_attrs(text, attrs) do
    %{
      role: "assistant",
      content: text,
      kind: "text",
      in_reply_to: value(attrs, :in_reply_to),
      metadata: text_metadata(attrs)
    }
    |> maybe_put(:blocks, present_list(value(attrs, :blocks)))
  end

  # A reply outside any turn (a delivery) has no turn to name, only a Live
  # call's row has a call, only a scheduled job's or a cue's message has an
  # origin, and only an answer that repeats how a card ended names the card.
  # A row with none stores no metadata.
  defp text_metadata(attrs) do
    [
      {"turn_id", :turn_id},
      {"call", :call},
      {"origin", :origin},
      {"echoes_approval", :echoes_approval}
    ]
    |> Enum.map(fn {name, key} -> {name, value(attrs, key)} end)
    |> Enum.reject(&is_nil(elem(&1, 1)))
    |> case do
      [] -> nil
      present -> Map.new(present)
    end
  end

  defp client_output?(attrs) do
    is_binary(value(attrs, :in_reply_to)) and value(attrs, :in_reply_to) != "" and
      is_integer(value(attrs, :attempt)) and value(attrs, :attempt) > 0
  end

  defp proactive_output_key(key, attrs) do
    case value(attrs, :proactive_part_id) do
      nil -> key
      part_id -> "#{key}:#{part_id}"
    end
  end

  defp text_key(text), do: "text:" <> content_digest(text)

  defp content_digest(content) do
    :crypto.hash(:sha256, content)
    |> Base.url_encode64(padding: false)
  end

  defp approval_routes(:sandbox, token),
    do: {"/confirm #{token}", "/deny #{token}", @sandbox_ttl_s}

  defp approval_routes(:soul, token),
    do: {"/soul apply #{token}", "/soul deny #{token}", @soul_ttl_s}

  # A heal's proposal is routed by its heal's id on the answer rail, and
  # lives as long as its spec says: it has no default.
  defp approval_routes(:job_change, token), do: {"/confirm #{token}", "/deny #{token}", nil}

  # A skill proposal is answered by the commands a chat's buttons synthesize
  # (`Gateway.Commands.Skills`), and has no default lifetime either.
  defp approval_routes(:skill, token),
    do: {"/skills approve #{token}", "/skills deny #{token}", nil}

  # A card lives as its spec says, else as its kind does; a heal's proposal
  # and a skill proposal have no default, and one sent without its lifetime
  # fails here.
  defp ttl_s(spec, default) do
    case Map.get(spec, :ttl_s, default) do
      ttl_s when is_integer(ttl_s) and ttl_s > 0 -> ttl_s
    end
  end

  # Always allow is `/always` with the card's token, which only a question
  # waiting in its call takes (`Gateway.Commands.Sandbox`): a sandbox card
  # whose answers name it.
  defp always_route(%{kind: :sandbox, token: token, actions: %{always_allow: words}})
       when is_binary(words),
       do: "/always #{token}"

  defp always_route(_spec), do: nil

  # The card's text: a card that has lines shows them alone, since the app
  # draws the detail and the buttons apart and its text is written for a chat,
  # with how to type an answer; those of a question that offers Always allow a
  # paragraph each (the question, then the sentence on the third answer). Every
  # other card shows its text.
  defp shown_text(%{
         kind: :sandbox,
         lines: [_first | _rest] = lines,
         actions: %{always_allow: _}
       }),
       do: Enum.join(lines, "\n\n")

  defp shown_text(%{lines: [_first | _rest] = lines}), do: Enum.join(lines, "\n")
  defp shown_text(%{kind: kind, text: text}) when kind in [:sandbox, :soul], do: text

  defp scrub(text, words), do: String.replace(text, words, "", global: true)

  defp error_code(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp error_code(_reason), do: "turn_failed"
  defp turn_error_message(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp turn_error_message(reason), do: error_message(reason)

  # A row stored before metadata dropped its nulls still carries them.
  defp present_metadata(metadata) when is_map(metadata) do
    present = Map.reject(metadata, fn {_key, value} -> is_nil(value) end)
    if map_size(present) == 0, do: nil, else: present
  end

  defp present_metadata(metadata), do: metadata

  # The card a reply only echoes is stored in its row's metadata and shipped
  # beside it, so a client reads it in one place on every event.
  defp echoed_approval(%{"echoes_approval" => approval_id}) when is_binary(approval_id),
    do: approval_id

  defp echoed_approval(_metadata), do: nil

  # The card the user's row answered, stored and shipped the same way.
  defp kept_answer(%{"answers_approval" => answer}) when is_map(answer), do: answer
  defp kept_answer(_metadata), do: nil

  defp without_approvals(metadata) when is_map(metadata),
    do: Map.drop(metadata, ["echoes_approval", "answers_approval"])

  defp without_approvals(metadata), do: metadata

  defp preview_cards(previews) when is_list(previews) and previews != [] do
    Enum.map(previews, fn preview ->
      preview
      |> Map.take(~w(link url site title description))
      |> maybe_put("image_ref", get_in(preview, ["image", "ref"]))
      |> maybe_put("icon_ref", get_in(preview, ["icon", "ref"]))
    end)
  end

  defp preview_cards(_previews), do: nil

  defp present_list([_ | _] = list), do: list
  defp present_list(_empty), do: nil

  defp value(map, key) when is_map(map),
    do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
