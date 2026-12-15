defmodule FermixCore.Memory.CompactionTelemetry do
  @moduledoc """
  The single owner of conversation compaction's telemetry: a turn's compaction
  of its conversation (`Agents.TurnRunner`, before the main call and after the
  reply) and `/compact` (`FermixChannels.Gateway.Commands.Compact`). Each runs
  in passes (`Memory.Compactor`), and these say what came of them:

      [:fermix, :compaction, :auto]          # a committed pass of a turn's compaction
      [:fermix, :compaction, :forced]        # a committed pass of /compact
      [:fermix, :compaction, :auto_skipped]  # a turn's compaction that did not run,
                                             # or a pass of it that committed nothing

  A turn's events carry that turn's `session_id`, and its `parent_session` when
  it has one (a Live hand-off's call), so a compaction correlates with the
  turn's provider calls, before its reply and after it. They also carry the
  `phase` that tells which of the turn's two compactions they belong to:
  `:preflight`, the one `TurnRunner.run/5` makes before the main call, or
  `:post_delivery`, the one `TurnRunner.commit/4` makes after the reply was
  delivered. `/compact` runs outside any turn, and its summary calls carry no
  session (their routes come from `Providers.Selection`), so `:forced` carries
  neither a session nor a phase: like a plugin distribution op, it is a
  sessionless row.

  Every event names its conversation: `conversation_key`, and the key's
  `channel` and `chat_id` under the names the memory reviewer's events give
  them, which the Opik exporter makes the thread (`channel:chat_id`) of each
  compaction's own trace. Every event also names `agent` (`"main"`: the
  conversation is the Main Agent's), which `Trace.TelemetryHandler` makes the
  row's agent, and a committed pass names its `trigger`, `:auto` or `:forced`.
  Never hand-roll these events elsewhere.
  """

  alias FermixCore.Agents.ConversationKey
  alias FermixCore.Memory.Compactor
  alias FermixCore.Telemetry

  @auto_event [:fermix, :compaction, :auto]
  @forced_event [:fermix, :compaction, :forced]
  @auto_skipped_event [:fermix, :compaction, :auto_skipped]

  @agent "main"

  @trace_event_definitions [
    %{
      event: @auto_event,
      trace_event: "conversation_compaction",
      trace_type: :agent_event,
      agent_field: :agent
    },
    %{
      event: @forced_event,
      trace_event: "conversation_compaction",
      trace_type: :agent_event,
      agent_field: :agent
    },
    %{
      event: @auto_skipped_event,
      trace_event: "conversation_compaction_skipped",
      trace_type: :agent_event,
      agent_field: :agent
    }
  ]

  @typedoc """
  Which of a turn's two compactions: the one before the main call, or the one
  after the reply was delivered.
  """
  @type phase :: :preflight | :post_delivery

  @typedoc """
  The conversation a turn compacts, the phase of the turn's compaction, and the
  turn it belongs to: what every event of that compaction carries. From
  `subject/3`.
  """
  @type subject :: %{
          required(:conversation_key) => ConversationKey.t(),
          required(:phase) => phase(),
          optional(:session_id) => String.t(),
          optional(:parent_session) => String.t()
        }

  @typedoc """
  One committed pass: which pass of its request it was, whether it left older
  turns its summary call could not take, its history's size by the byte
  estimate before and after it, and its summary call's time with retries and
  failover.
  """
  @type pass :: %{
          pass: pos_integer(),
          more?: boolean(),
          before_tokens: non_neg_integer(),
          after_tokens: non_neg_integer(),
          duration_us: non_neg_integer()
        }

  @spec trace_event_definitions() :: [map()]
  def trace_event_definitions, do: @trace_event_definitions

  @doc """
  The subject of a turn's compaction: `conversation_key`, its `phase`, and the
  correlation `run` carries (`session_id`, `parent_session`;
  `FermixCore.Telemetry.correlation/1`).
  """
  @spec subject(ConversationKey.t(), phase(), map()) :: subject()
  def subject({channel, chat_id, _thread_scope} = conversation_key, phase, run)
      when is_binary(channel) and is_binary(chat_id) and phase in [:preflight, :post_delivery] and
             is_map(run) do
    run
    |> Telemetry.correlation()
    |> Map.merge(%{conversation_key: conversation_key, phase: phase})
  end

  @doc "A turn's committed pass, summarized on `route_key`."
  @spec auto(subject(), pass(), %{provider: atom(), model: String.t()}) :: :ok
  def auto(
        %{conversation_key: key, phase: _phase} = subject,
        pass,
        %{provider: provider, model: model}
      )
      when is_atom(provider) and is_binary(model) do
    metadata =
      subject
      |> Map.merge(conversation(key))
      |> Map.merge(pass_metadata(pass, :auto))
      |> Map.merge(%{provider: provider, model: model})

    :telemetry.execute(@auto_event, measurements(pass), metadata)
  end

  @doc "A committed pass of `/compact` in the conversation `conversation_key`."
  @spec forced(ConversationKey.t(), pass()) :: :ok
  def forced({channel, chat_id, _thread_scope} = conversation_key, pass)
      when is_binary(channel) and is_binary(chat_id) do
    metadata = Map.merge(pass_metadata(pass, :forced), conversation(conversation_key))
    :telemetry.execute(@forced_event, measurements(pass), metadata)
  end

  @doc """
  A turn's compaction that did not run, or a pass of it that committed nothing,
  and why: an atom of the turn's own (`:under_threshold`, `:failure_backoff`,
  `:no_prior_measurement`, `:nothing_to_compact`, `:stale_history`), a snapshot
  that could not be read, or the summary call's failure as the provider gave it.
  """
  @spec auto_skipped(subject(), term()) :: :ok
  def auto_skipped(%{conversation_key: key, phase: _phase} = subject, reason) do
    metadata =
      subject
      |> Map.merge(conversation(key))
      |> Map.merge(%{agent: @agent, reason: reason})

    :telemetry.execute(@auto_skipped_event, %{count: 1}, metadata)
  end

  # What every event names of its conversation: the key, and its channel and
  # chat under the names the memory reviewer's events use.
  defp conversation({channel, chat_id, _thread_scope} = conversation_key)
       when is_binary(channel) and is_binary(chat_id) do
    %{conversation_key: conversation_key, channel: channel, chat_id: chat_id}
  end

  defp measurements(%{before_tokens: before, after_tokens: after_tokens, duration_us: duration})
       when is_integer(before) and before >= 0 and is_integer(after_tokens) and
              after_tokens >= 0 and is_integer(duration) and duration >= 0 do
    %{before_tokens: before, after_tokens: after_tokens, duration_us: duration}
  end

  defp pass_metadata(%{pass: pass, more?: more?}, trigger)
       when is_integer(pass) and pass > 0 and is_boolean(more?) do
    %{
      agent: @agent,
      trigger: trigger,
      pass: pass,
      max_passes: Compactor.max_passes(),
      more?: more?
    }
  end
end
