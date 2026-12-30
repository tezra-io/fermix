defmodule FermixCore.PhoneCalls.Grok.Voice do
  @moduledoc """
  What xAI's realtime wire is on a phone call, pure: the session a call's
  voice is configured with, the events its bridge sends the voice for what
  the call's worker says (`PhoneCalls.CallTransport`), and what the voice's
  own events become in the seam's vocabulary. The socket, its framing and
  its decoding are `Realtime.XAIRealtimeClient`'s, shared with Talk to
  Fermix; the turn taking is `Realtime.GrokTurn`'s; this module is only what
  is particular to a phone call.

  ## The session

  Telephone audio both ways (`audio/pcmu`, G.711 mu-law at 8 kHz, as the
  phone helper carries it), server VAD with no idle nudge, the voice the
  call's row was admitted with, the rendered telephone instructions, and
  exactly two functions, never a hosted xAI tool, each described in the
  `grok.1` prompt policy's words (`PhoneCalls.Prompt.functions/1`), whose
  outputs for a call that does not run are the policy's too
  (`PhoneCalls.Prompt.function_outputs/1`):

    * `ask_fermix`, with no parameters: the voice hands work to Fermix. Its
      backend turn reads the conversation itself, so the voice's wording of
      what it heard is never taken as fact.
    * `end_call`, with one required `reason`, one of the reasons a call ends
      on (`CallControls.finish_reasons/0`) and no free text: the voice ends
      the call itself, after its goodbye.

  ## What the worker says

  xAI documents a session's instructions and a response's own, and no
  `system` conversation item, so nothing the voice must know rides in one
  and no message item is ever sent: the call's brief and how it opens end
  the session's instructions (`PhoneCalls.Prompt`'s `grok.1` policy). The
  worker's `send_commentary/3` is, for a delegation, that function call's
  output, the text itself (`commentary_event/3`); with no delegation it is
  the call's opening, said in the response asked for next, whose
  instructions are the session's followed by it (`opening_event/3`), as
  Talk to Fermix's greeting is said. Whether and when a `response.create`
  goes is `Realtime.GrokTurn`'s decision, never this module's.

  ## What the voice says

  A function call becomes the seam's delegation or finish, or a refusal the
  voice can recover from (`function_call/1`); a transcript and a vendor
  error become the seam's events (`event/2`); a socket that never opened
  becomes the create's refusal or `not_sent` (`connect_failure/1`). Three
  more outputs answer a call the bridge does not run: an `end_call` the
  called party spoke over (`call_goes_on/0`), a call of a response they
  interrupted (`interrupted/0`) and one past a response's bound on calls
  (`too_many_calls/0`). Nothing here scrubs: the transport passes everything
  it hands on through the call's scrub (`PhoneCalls.SecretScrub`).

  The shapes are held to `test/fixtures/phone_calls/grok_voice_wire.json`.
  """

  alias FermixCore.PhoneCalls.CallControls
  alias FermixCore.PhoneCalls.CallTransport
  alias FermixCore.PhoneCalls.Prompt
  alias FermixCore.Realtime.XAIRealtimeClient

  @ask_fermix "ask_fermix"
  @end_call "end_call"
  # The prompt policy whose words describe the two functions and answer them.
  @policy "grok.1"
  # A call to either function is a few bytes; a longer one is no call to
  # them and is refused unread.
  @max_arguments_bytes 1_024

  # The reasons as the voice names them, in `CallControls`' order.
  @reason_words Enum.map(CallControls.finish_reasons(), &Atom.to_string/1)
  @reasons Map.new(CallControls.finish_reasons(), &{Atom.to_string(&1), &1})

  @typedoc "The bridge's own offsets for a transcript fragment, each `nil` when unknown."
  @type offsets :: %{start_ms: non_neg_integer() | nil, end_ms: non_neg_integer() | nil}

  @doc "The function the voice hands work to Fermix with."
  @spec ask_fermix() :: String.t()
  def ask_fermix, do: @ask_fermix

  @doc "The function the voice ends the call with."
  @spec end_call() :: String.t()
  def end_call, do: @end_call

  @doc "The output answering an `end_call` the called party spoke over: the call goes on."
  @spec call_goes_on() :: String.t()
  def call_goes_on, do: outputs().call_goes_on

  @doc "The output answering a call of a response the called party interrupted: it did not run."
  @spec interrupted() :: String.t()
  def interrupted, do: outputs().interrupted

  @doc "The output answering a call past its response's bound on calls: it did not run."
  @spec too_many_calls() :: String.t()
  def too_many_calls, do: outputs().too_many_calls

  @doc """
  The `session.update` a call's voice is configured with: `instructions`
  (`PhoneCalls.Prompt`'s, rendered for the call) and `voice` (the row's).
  """
  @spec session_update(String.t(), String.t()) :: map()
  def session_update(instructions, voice)
      when is_binary(instructions) and instructions != "" and is_binary(voice) and voice != "" do
    words = Prompt.functions(@policy)

    XAIRealtimeClient.session_update_event(%{
      instructions: instructions,
      voice: voice,
      tools: [ask_fermix_tool(words), end_call_tool(words)],
      audio: %{input: XAIRealtimeClient.pcmu_format(), output: XAIRealtimeClient.pcmu_format()}
    })
  end

  @doc """
  What the worker's `send_commentary/3` sends the voice for a delegation,
  under `item_id`: that function call's (`call_id`) output, the text itself.
  """
  @spec commentary_event(String.t(), String.t(), String.t()) :: map()
  def commentary_event(item_id, call_id, text) when is_binary(call_id) and is_binary(text),
    do: XAIRealtimeClient.function_output_event(item_id, call_id, text)

  @doc """
  The response that says the call's opening, the worker's `send_commentary/3`
  with no delegation, asked for as `continuation_id`: its instructions are the
  session's (`instructions`) followed by `opening`. xAI's per-response
  instructions stand in for the session's for that one response, so they
  carry the whole prompt, the call's brief with it.
  """
  @spec opening_event(String.t(), String.t(), String.t()) :: map()
  def opening_event(continuation_id, instructions, opening)
      when is_binary(instructions) and instructions != "" and is_binary(opening) and
             opening != "",
      do:
        XAIRealtimeClient.response_create_event(
          continuation_id,
          instructions <> "\n\n" <> opening
        )

  @doc """
  What one of the voice's function calls (`XAIRealtimeClient`'s
  `t:function_call/0`) is: `ask_fermix` with no arguments is the seam's
  delegation, under the call's own `call_id`; `end_call` with one of the
  reasons is the seam's finish. Anything else (another function, arguments
  that are not the expected JSON object, an unknown reason, a key the
  function does not take) is `{:refused, output}`: the output to answer the
  call with, which the voice can recover from.
  """
  @spec function_call(XAIRealtimeClient.function_call()) ::
          {:ok, CallTransport.event()} | {:refused, String.t()}
  def function_call(%{name: name, arguments: arguments, call_id: call_id})
      when is_binary(name) and is_binary(arguments) and is_binary(call_id) and call_id != "" do
    with {:ok, fields} <- arguments(name, arguments), do: called(name, fields, call_id)
  end

  defp arguments(name, _arguments) when name not in [@ask_fermix, @end_call],
    do: {:refused, outputs().unknown_function}

  defp arguments(name, arguments) when byte_size(arguments) > @max_arguments_bytes,
    do: {:refused, refused_arguments(name)}

  defp arguments(name, arguments) do
    case Jason.decode(arguments) do
      {:ok, %{} = fields} -> {:ok, fields}
      _not_an_object -> {:refused, refused_arguments(name)}
    end
  end

  defp called(@ask_fermix, fields, call_id) when map_size(fields) == 0,
    do: {:ok, {:delegation, %{id: call_id, target: "client", offset_ms: nil, event_id: nil}}}

  defp called(@end_call, %{"reason" => word} = fields, _call_id)
       when map_size(fields) == 1 and is_map_key(@reasons, word),
       do: {:ok, {:finish, %{reason: Map.fetch!(@reasons, word), event_id: nil}}}

  defp called(name, _fields, _call_id), do: {:refused, refused_arguments(name)}

  defp refused_arguments(@ask_fermix), do: outputs().ask_fermix_arguments
  defp refused_arguments(@end_call), do: outputs().end_call_reason

  defp outputs, do: Prompt.function_outputs(@policy)

  @doc """
  The seam's event for one of the voice's other decoded events
  (`XAIRealtimeClient.decode_server_event/1`), or `:none` for an event the
  seam has no word for (the bridge acts on those itself). A completed input
  transcription is a `:remote` transcript fragment and an output transcript
  delta an `:assistant` one, each at the bridge's own `offsets`; a vendor
  `error` is `:vendor_error`. xAI's events carry no id the decoder keeps, so
  `event_id` is `nil`.
  """
  @spec event(XAIRealtimeClient.server_event(), offsets()) :: {:ok, CallTransport.event()} | :none
  def event({:user_transcript, _item_id, text}, offsets) when is_binary(text),
    do: {:ok, transcript(:remote, text, offsets)}

  def event({:assistant_transcript_delta, _response_id, _item_id, text}, offsets)
      when is_binary(text),
      do: {:ok, transcript(:assistant, text, offsets)}

  def event({:error, %{type: type, code: code, message: message, param: param}}, %{} = _offsets) do
    {:ok,
     {:vendor_error,
      %{
        type: type,
        code: code,
        message: message,
        param: param,
        client_event_id: nil,
        event_id: nil
      }}}
  end

  def event(event, %{} = _offsets) when is_tuple(event), do: :none

  defp transcript(speaker, text, %{start_ms: start_ms, end_ms: end_ms}),
    do:
      {:transcript,
       %{speaker: speaker, text: text, start_ms: start_ms, end_ms: end_ms, event_id: nil}}

  @doc """
  A voice session that never opened, as the create's result: the socket's
  process ends with `{:error, error}` when its connect fails (its `EXIT`),
  and `error` is read here. A refused upgrade (`WebSockex.RequestError`) is
  xAI's own refusal, `{:rejected, status, vendor}` in its words, the status
  line's phrase; every other failure (a connect that never completed,
  `WebSockex.ConnError`, or an upgrade answered wrongly) is `{:not_sent,
  reason}`: the voice session opens before anything is dialed, so nothing
  was. Never the key: no field of either carries a header.
  """
  @spec connect_failure(Exception.t()) ::
          {:rejected, pos_integer(), CallTransport.vendor()} | {:not_sent, term()}
  def connect_failure(%WebSockex.RequestError{code: status, message: phrase})
      when is_integer(status) and status > 0,
      do: {:rejected, status, %{message: phrase(phrase), code: nil, type: nil}}

  def connect_failure(%WebSockex.ConnError{original: original}),
    do: {:not_sent, {:transport, original}}

  def connect_failure(%WebSockex.HandshakeError{}),
    do: {:not_sent, {:handshake, :accept_mismatch}}

  def connect_failure(%{__exception__: true, __struct__: module}),
    do: {:not_sent, {:connect_failed, module}}

  defp phrase(phrase) when is_binary(phrase) and phrase != "", do: phrase
  defp phrase(_none), do: nil

  defp ask_fermix_tool(words) do
    %{
      type: "function",
      name: @ask_fermix,
      description: words.ask_fermix,
      parameters: %{type: "object", properties: %{}, additionalProperties: false}
    }
  end

  defp end_call_tool(words) do
    %{
      type: "function",
      name: @end_call,
      description: words.end_call,
      parameters: %{
        type: "object",
        properties: %{
          reason: %{type: "string", enum: @reason_words, description: words.end_call_reason}
        },
        required: ["reason"],
        additionalProperties: false
      }
    }
  end
end
