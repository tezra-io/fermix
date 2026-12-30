defmodule FermixCore.PhoneCalls.Grok.Session.Printable do
  @moduledoc """
  What a Grok call's bridge (`Grok.Session`) prints of itself in a crash
  report or `:sys.get_status/1`, the manner of `Call.Printable`: its state
  with no secret and none of the call's words, and the message in hand by
  its kind. Pure.

  Taken out: the create request (the API key, the connection's password, the
  instructions and the brief), the scrub (which holds every form of both
  secrets), the voice's socket options, the words held for a worker not yet
  attached, the keys pressed (each becomes a count), and the conversation,
  which holds the instructions, the opening, audio and what was said, and
  prints as where it stands alone.
  """

  alias FermixCore.PhoneCalls.Call.Printable, as: CallPrintable
  alias FermixCore.PhoneCalls.Grok.Conversation

  @doc "The bridge's state without its secrets or the call's words."
  @spec state(term()) :: term()
  def state(%{scrub: _scrub, conversation: %Conversation{} = conversation} = state) do
    %{
      state
      | request: redacted(state.request),
        scrub: :redacted,
        socket_opts: :redacted,
        outbox: {:messages, state.held},
        keys: {:keys, map_size(state.keys)},
        conversation: conversation(conversation)
    }
  end

  def state(state), do: state

  @doc "A message the bridge handles, by its kind: never audio, words or a key."
  @spec message(term()) :: term()
  def message({:phone_leg, leg, {kind, _value}}) when is_atom(kind), do: {:phone_leg, leg, kind}

  def message({:phone_leg, leg, {kind, _id, _value}}) when is_atom(kind),
    do: {:phone_leg, leg, kind}

  def message({:xai_realtime_event, socket, event}) when is_tuple(event),
    do: {:xai_realtime_event, socket, elem(event, 0)}

  def message({:xai_realtime_error, socket, reason}),
    do: {:xai_realtime_error, socket, CallPrintable.reason(reason)}

  def message({:commentary, delegation_id, _text}), do: {:commentary, delegation_id, :redacted}
  def message({:press, _key}), do: {:press, :redacted}
  def message({:EXIT, pid, reason}), do: {:EXIT, pid, CallPrintable.reason(reason)}
  def message(message), do: message

  defp conversation(conversation) do
    %{
      drained?: Conversation.drained?(conversation),
      pending: MapSet.size(conversation.pending),
      continuation: conversation.continuation && elem(conversation.continuation, 0)
    }
  end

  defp redacted(nil), do: nil
  defp redacted(_value), do: :redacted
end
