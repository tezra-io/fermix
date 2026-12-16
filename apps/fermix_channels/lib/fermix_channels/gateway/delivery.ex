defmodule FermixChannels.Gateway.Delivery do
  @moduledoc """
  Renders and sends an outbound reply to a channel.

  `build_deliver/1` turns a `ReplyContext` into the delivery closure the rest of
  the gateway uses — for the final turn reply, mid-turn channel-tool sends
  (`send_attachment`), and system (slash-command) replies. The closure delegates
  to the adapter's `build_text_reply`/`build_media_reply` (which own text
  splitting, media byte caps, and platform retry hints) and wraps each send in
  `[:fermix, :channel, :reply]` telemetry.

  This is the single channel-delivery path: core turn execution returns a
  response and never calls a reply closure itself; the gateway delivers.
  """

  require Logger

  alias FermixChannels.Companion.Turns
  alias FermixChannels.Gateway.Message
  alias FermixChannels.Gateway.ReplyContext
  alias FermixCore.Reply
  alias FermixCore.Telemetry

  # The approval kinds a structured spec may carry: a sandbox change, a SOUL.md
  # change, a watcher's card (a follow-up, its approval prompt, or a mandate's
  # proposal; M60_WATCHER_CODING_RUNS.md §6), and a heal's proposal for a job
  # (M106 §5.7).
  @approval_kinds [:sandbox, :soul, :follow_up, :mandate, :job_change]

  @doc "Build the delivery closure for a destination."
  @spec build_deliver(ReplyContext.t()) :: Reply.reply_fn()
  def build_deliver(%ReplyContext{channel: channel, message: message}) do
    text_reply = channel.build_text_reply(message)
    media_reply = channel.build_media_reply(message)

    fn
      {:private_brief, text} when is_binary(text) and is_function(message.private_reply, 1) ->
        Turns.reply(message, text, private_brief: message.private_reply)

      {:private_brief, _} ->
        {:error, :private_route_required}

      {:text, text} when is_binary(text) ->
        observe_reply(fn -> text_reply.(text) end, :text, nil, message)

      {:media, %{kind: kind} = media_part} ->
        observe_reply(fn -> media_reply.(media_part) end, :media, kind, message)

      {:react, emoji} when is_binary(emoji) ->
        deliver_reaction(channel, message, emoji)

      {:approval_prompt, text, token} when is_binary(text) and is_binary(token) ->
        deliver_approval(channel, message, text_reply, text, token)

      {:approval_prompt, %{kind: kind, text: text, token: token} = spec}
      when kind in @approval_kinds and is_binary(text) and is_binary(token) ->
        deliver_structured_approval(channel, message, text_reply, spec)

      {:approval_answer, message_id, text} when is_binary(message_id) and is_binary(text) ->
        deliver_approval_answer(channel, message, text_reply, message_id, text)

      {:approval_echo, approval_id, text}
      when is_binary(approval_id) and approval_id != "" and is_binary(text) ->
        deliver_approval_echo(channel, message, text_reply, approval_id, text)

      other ->
        {:error, {:invalid_reply_part, other}}
    end
  end

  # One-tap approval is a per-channel capability, not a runtime degrade: a channel
  # that renders an approve affordance implements `send_approval/3`; every other
  # channel delivers the same prompt text (which carries the tap-to-copy
  # `/confirm <token>` command) through the text closure already built above.
  defp deliver_approval(channel, message, text_reply, text, token) do
    cond do
      function_exported?(channel, :send_approval, 2) ->
        spec = %{kind: :sandbox, text: text, token: token, ttl_s: 60}
        observe_reply(fn -> channel.send_approval(message, spec) end, :text, nil, message)

      function_exported?(channel, :send_approval, 3) ->
        observe_reply(fn -> channel.send_approval(message, text, token) end, :text, nil, message)

      true ->
        observe_reply(fn -> text_reply.(text) end, :text, nil, message)
    end
  end

  # Answering on the tapped card is a per-channel capability, as the buttons
  # are: a channel whose taps carry the card's id edits it (`edit_approval/3`);
  # every other one delivers the same line as a reply.
  defp deliver_approval_answer(channel, message, text_reply, message_id, text) do
    if function_exported?(channel, :edit_approval, 3) do
      observe_reply(
        fn -> channel.edit_approval(message, message_id, text) end,
        :text,
        nil,
        message
      )
    else
      observe_reply(fn -> text_reply.(text) end, :text, nil, message)
    end
  end

  # Naming the card an answer only echoes is a per-channel capability too: a
  # channel that stores it with the row (the Fermix apps) implements
  # `send_approval_echo/3`; every other one delivers the line as a reply,
  # exactly as `{:text, text}`.
  defp deliver_approval_echo(channel, message, text_reply, approval_id, text) do
    if function_exported?(channel, :send_approval_echo, 3) do
      observe_reply(
        fn -> channel.send_approval_echo(message, approval_id, text) end,
        :text,
        nil,
        message
      )
    else
      observe_reply(fn -> text_reply.(text) end, :text, nil, message)
    end
  end

  # A channel that draws only the one-tap `/confirm` button (`send_approval/3`)
  # still draws it for a sandbox-kind card, whose window it does not show.
  defp deliver_structured_approval(channel, message, text_reply, spec) do
    cond do
      function_exported?(channel, :send_approval, 2) ->
        observe_reply(fn -> channel.send_approval(message, spec) end, :text, nil, message)

      spec.kind == :sandbox and function_exported?(channel, :send_approval, 3) ->
        observe_reply(
          fn -> channel.send_approval(message, spec.text, spec.token) end,
          :text,
          nil,
          message
        )

      true ->
        observe_reply(fn -> text_reply.(spec.text) end, :text, nil, message)
    end
  end

  # `message` is closed over by build_deliver, so the platform reaction target is
  # available with no new plumbing. Defense-in-depth gate: a non-reaction channel
  # is never advertised the `react` tool, but if a `{:react,_}` ever reaches one,
  # fail loud instead of dispatching to an undefined callback.
  defp deliver_reaction(channel, message, emoji) do
    if function_exported?(channel, :react, 2) do
      observe_reply(fn -> channel.react(message, emoji) end, :reaction, nil, message)
    else
      {:error, :reaction_unsupported}
    end
  end

  @doc """
  Build the delivery closure, honoring an explicit `reply_fn` override (e.g. the
  CLI sync path captures the reply instead of sending it through the adapter).
  """
  @spec build_deliver(ReplyContext.t(), Reply.reply_fn() | nil) :: Reply.reply_fn()
  def build_deliver(%ReplyContext{message: message}, override) when is_function(override, 1) do
    fn part ->
      observe_reply(fn -> override.(for_override(part)) end, :override, nil, message)
    end
  end

  def build_deliver(%ReplyContext{} = reply_context, nil), do: build_deliver(reply_context)

  # An override replaces the channel adapter entirely (CLI sync capture, bench
  # runner), so the one-tap affordance a structured spec carries has nothing to
  # render it. This is the single seam every override goes through, so the spec
  # is flattened here: exactly one approval shape ever reaches an override,
  # instead of each override growing its own second clause, and an answer on a
  # tapped card, or one that only echoes a card's end, is its line as text. An
  # unknown `kind` passes through untouched and the override rejects it as an
  # invalid part.
  defp for_override({:approval_prompt, %{kind: kind, text: text, token: token}})
       when kind in @approval_kinds and is_binary(text) and is_binary(token) do
    {:approval_prompt, text, token}
  end

  defp for_override({:approval_answer, message_id, text})
       when is_binary(message_id) and is_binary(text),
       do: {:text, text}

  defp for_override({:approval_echo, approval_id, text})
       when is_binary(approval_id) and approval_id != "" and is_binary(text),
       do: {:text, text}

  defp for_override(part), do: part

  @doc "One-shot delivery of a single outbound part (used for system replies)."
  @spec deliver(ReplyContext.t(), Reply.outbound()) :: :ok | {:error, term()}
  def deliver(%ReplyContext{} = reply_context, outbound) do
    build_deliver(reply_context).(outbound)
  end

  @spec observe_reply(
          (-> term()),
          :override | :text | :media | :reaction,
          Reply.media_kind() | nil,
          Message.t()
        ) :: :ok | {:error, term()}
  defp observe_reply(fun, reply_type, media_kind, message) when is_function(fun, 0) do
    {result, duration_us} = Telemetry.timed_us(fun)
    emit_channel_reply_telemetry(message, result, reply_type, media_kind, duration_us)
    observe_reply_result(result, reply_type, media_kind)
  end

  defp observe_reply_result(:ok, _reply_type, _media_kind), do: :ok

  defp observe_reply_result({:error, reason} = error, reply_type, media_kind) do
    Logger.error("Channel reply delivery failed: #{inspect(reason)}")

    if reply_type == :media do
      :telemetry.execute(
        [:fermix, :channel, :media_send_error],
        %{count: 1},
        %{kind: media_kind, reason: reason}
      )
    end

    error
  end

  defp observe_reply_result(_other, _reply_type, _media_kind), do: :ok

  defp emit_channel_reply_telemetry(message, result, reply_type, media_kind, duration_us) do
    metadata =
      %{
        channel: message.channel,
        reply_type: reply_type,
        status: result_status(result)
      }
      |> maybe_put_metadata(:media_kind, media_kind)

    :telemetry.execute(
      [:fermix, :channel, :reply],
      %{duration_us: duration_us},
      metadata
    )
  end

  defp result_status(:ok), do: :ok
  defp result_status({:ok, _value}), do: :ok
  defp result_status({:error, _reason}), do: :error
  defp result_status(_other), do: :ok

  defp maybe_put_metadata(metadata, _key, nil), do: metadata
  defp maybe_put_metadata(metadata, key, value), do: Map.put(metadata, key, value)
end
