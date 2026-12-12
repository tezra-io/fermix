defmodule FermixCore.PhoneCalls.OpenAILive.Controls do
  @moduledoc """
  The client events a phone call's sideband sends, built as plain maps.

  Pure: `Sideband` sends what these build. The append events are the local
  voice client's own (`Realtime.OpenAILiveClient`), because the sideband takes
  the same `session.instructions.append`, `session.thinking.append` and
  `session.commentary.append`, with `delegation_id` always present and `null`
  meaning the whole session (OpenAI, *Sideband WebSocket* reference). Content is
  plain text of at most 500 tokens per append; the caller keeps it short, since
  only the vendor can count its tokens.

  ## Keypad

  `transport.dtmf.send` carries exactly one key of the telephone's keypad
  (`Call.Keypad.dtmf_key?/1`: `0`-`9`, `A`-`D`, `*` or `#`) and an
  `event_id`. Success comes back as `transport.dtmf.sent` with that id as
  `client_event_id`; a refusal as `error` with it as `error.client_event_id`.
  `Events` normalizes either into the seam's vocabulary, which
  `Call.Keypad.dtmf_outcome/2` reads. One key per event: a sequence is the
  caller's, key by key, each after the previous one's acknowledgement. An
  acknowledgement that never comes leaves the key unconfirmed, not unsent, and
  a key is never sent again because its acknowledgement is late.
  """

  alias FermixCore.PhoneCalls.Call.Keypad
  alias FermixCore.Realtime.OpenAILiveClient

  @doc "A fresh client event id, unique for the life of this node."
  @spec new_event_id() :: String.t()
  def new_event_id, do: OpenAILiveClient.new_event_id()

  @doc """
  One keypad press. `{:error, :invalid_dtmf_key}` for anything but a single
  allowed key; the refusal never repeats the value.
  """
  @spec dtmf_event(String.t(), String.t()) :: {:ok, map()} | {:error, :invalid_dtmf_key}
  def dtmf_event(event_id, key) when is_binary(event_id) and event_id != "" and is_binary(key) do
    if Keypad.dtmf_key?(key),
      do: {:ok, %{type: "transport.dtmf.send", event_id: event_id, event: key}},
      else: {:error, :invalid_dtmf_key}
  end

  @doc "Spoken context: a delegation's result, or with `nil` something for the whole call."
  @spec commentary_event(String.t(), String.t() | nil, String.t()) :: map()
  def commentary_event(event_id, delegation_id, content)
      when is_binary(event_id) and (is_binary(delegation_id) or is_nil(delegation_id)) and
             is_binary(content) do
    {^event_id, event} =
      OpenAILiveClient.commentary_append_event(event_id, delegation_id, content)

    event
  end
end
