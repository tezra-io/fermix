defmodule FermixCore.PhoneCalls.Grok.Conversation do
  @moduledoc """
  The live conversation of a Grok call, pure: what each of the voice's
  events (`XAIRealtimeClient.decode_server_event/1`'s vocabulary), each 20 ms
  tick of the phone helper's clock and each word the call's worker has the
  voice say change, and the effects that follow, for the bridge
  (`Grok.Session`) to carry out in order:

    * `{:send, event}`: one event to the voice;
    * `{:play, frame}`: one frame to the phone (`PhoneLeg.play/2`);
    * `:clear_line`: the phone drops what it holds to play (`PhoneLeg.clear/1`);
    * `{:report, event}`: one of the seam's events for the worker, the
      called party's speech start among them (`remote_speech_started`, once
      per utterance, from the call's answer on: `call_answered/1`);
    * `{:end, cause}`: the bridge hangs up for `cause`, a close word of the
      seam's (`voice_overrun`);
    * `{:warn, what}`: something to log that changes nothing.

  It is built from three parts that are each one rule: `Grok.Playout` (what
  the voice said, played a frame a tick, so the worker hears it only once
  the called party has), `Realtime.GrokTurn` (when the voice may be asked to
  continue, and which responses a barge-in fenced) and `Grok.Utterances`
  (the called party's side, and the order the worker hears both in). There
  is no timer: the waits `GrokTurn` needs are counted in ticks, the grace
  after speech for the voice's own reply (`Limits.speech_end_grace_ms/0`)
  and the wait for a continuation asked for (`Limits.continuation_wait_ms/0`).
  A continuation is asked for exactly when `GrokTurn.due?/2` says, after
  every change (`continue/1`).

  The call's opening, the worker's commentary for the whole call, is no
  conversation item: it is the reply owed (`GrokTurn.owe/1`, the greeting
  Talk to Fermix owes the same way), asked for when due under the session's
  instructions, which the conversation holds from its start (`new/1`),
  followed by the opening (`Grok.Voice.opening_event/3`), and asked for so
  again while that reply has not started. Any response that starts first,
  the voice's own to the called party among them, has answered it.

  Functions: `ask_fermix` is the seam's delegation at once, and its answer
  is the worker's `commentary/4`, sent as the function's output; `end_call`
  with one of the call's reasons is a finish marker in the play queue,
  never answered, reported once what came before it has been played (for
  `voicemail` at once: the queue and the phone's own are dropped first). A
  call `Grok.Voice` refuses, one past its response's bound, and one of a
  response a barge-in fenced are answered with an output instead of run,
  an `end_call` of a fenced response saying the call goes on.

  A barge-in, the called party speaking over what is still to play: the
  queue and the phone's are dropped, every response in progress is fenced,
  the voice is told where the listener stopped hearing each item cut short,
  and a finish the queue dropped is answered: the call goes on.

  Pure but for each item's id, minted fresh (`XAIRealtimeClient.new_item_id/0`).
  """

  alias FermixCore.PhoneCalls.CallTransport
  alias FermixCore.PhoneCalls.Grok.Playout
  alias FermixCore.PhoneCalls.Grok.Utterances
  alias FermixCore.PhoneCalls.Grok.Voice
  alias FermixCore.PhoneCalls.Limits
  alias FermixCore.Realtime.GrokTurn
  alias FermixCore.Realtime.XAIRealtimeClient

  @no_offsets %{start_ms: nil, end_ms: nil}

  @type effect ::
          {:send, map()}
          | {:play, String.t()}
          | :clear_line
          | {:report, CallTransport.event()}
          | {:end, String.t()}
          | {:warn, term()}

  @type t :: %__MODULE__{
          instructions: String.t(),
          opening: String.t() | nil,
          playout: Playout.t(),
          turn: GrokTurn.t(),
          utterances: Utterances.t(),
          vad_left: pos_integer() | nil,
          continuation: {String.t(), pos_integer()} | nil,
          pending: MapSet.t(String.t()),
          answered?: boolean()
        }

  @enforce_keys [:instructions]
  defstruct [
    # The session's instructions, which the reply saying the opening carries.
    :instructions,
    # The opening the worker had the voice say, while it is owed.
    opening: nil,
    playout: Playout.new(),
    turn: GrokTurn.new(),
    utterances: Utterances.new(),
    # Whether the call was answered: the called party is heard from then.
    answered?: false,
    # Ticks left of the grace after the called party stopped speaking.
    vad_left: nil,
    # The continuation asked for, and the ticks left for it to start.
    continuation: nil,
    # The `ask_fermix` calls the worker has still to answer.
    pending: MapSet.new()
  ]

  @doc "A conversation not yet begun, on a session configured with `instructions`."
  @spec new(String.t()) :: t()
  def new(instructions) when is_binary(instructions) and instructions != "",
    do: %__MODULE__{instructions: instructions}

  @doc "The call was answered: from here on the called party can be heard."
  @spec call_answered(t()) :: t()
  def call_answered(%__MODULE__{} = conversation), do: %{conversation | answered?: true}

  @doc "Whether nothing is left to play or to report."
  @spec drained?(t()) :: boolean()
  def drained?(%__MODULE__{playout: playout}), do: Playout.drained?(playout)

  @doc "One of the voice's decoded events."
  @spec voice(t(), XAIRealtimeClient.server_event()) :: {[effect()], t()}
  def voice(%__MODULE__{} = conversation, event) when is_tuple(event),
    do: event |> on(conversation) |> continue()

  @doc """
  One tick of the helper's clock: the words reached are reported (in the
  conversation's order), at most one frame is played, and the waits counted.
  """
  @spec tick(t()) :: {[effect()], t()}
  def tick(%__MODULE__{} = conversation) do
    {released, utterances} = Utterances.tick(conversation.utterances)
    {markers, frame, playout} = Playout.tick(conversation.playout)
    heard_ms = Utterances.heard_ms(utterances)
    {reached, utterances} = Utterances.reached(utterances, Enum.map(markers, &{&1, heard_ms}))
    conversation = %{conversation | utterances: utterances, playout: playout}
    reports = Enum.map(released ++ reached, &reached_report/1)
    {waits, conversation} = count_waits(conversation)

    continue({play(frame) ++ reports ++ waits, conversation})
  end

  @doc """
  The worker has the voice say `text`: for an `ask_fermix` call's id, that
  call's output as the item `item_id`, the first effect; for `nil`, the
  call's opening, a reply owed and no item (the module doc), whose
  `response.create` is the first effect when it is due now and there is none
  otherwise. `{:error, :not_pending}` for a call id the voice is not waiting
  on.
  """
  @spec commentary(t(), String.t() | nil, String.t(), String.t()) ::
          {:ok, [effect()], t()} | {:error, :not_pending}
  def commentary(%__MODULE__{} = conversation, nil, text, item_id)
      when is_binary(text) and text != "" and is_binary(item_id) do
    {effects, conversation} = continue({[], owe(%{conversation | opening: text})})
    {:ok, effects, conversation}
  end

  def commentary(%__MODULE__{} = conversation, call_id, text, item_id)
      when is_binary(call_id) and is_binary(text) and is_binary(item_id) do
    if MapSet.member?(conversation.pending, call_id) do
      said = {:send, Voice.commentary_event(item_id, call_id, text)}
      conversation = %{conversation | pending: MapSet.delete(conversation.pending, call_id)}
      {effects, conversation} = continue({[said], answered(conversation, call_id)})
      {:ok, effects, conversation}
    else
      {:error, :not_pending}
    end
  end

  # -- the voice's events ------------------------------------------------------

  defp on({:speech_started, item_id}, conversation) do
    started = speech_started(conversation, item_id)

    conversation = %{
      conversation
      | turn: GrokTurn.speech_started(conversation.turn),
        utterances: Utterances.speech_started(conversation.utterances, item_id),
        vad_left: nil
    }

    if Playout.drained?(conversation.playout),
      do: {started, conversation},
      else: with_effects(started, barge_in(conversation))
  end

  defp on({:speech_stopped, item_id}, conversation) do
    {[],
     %{
       conversation
       | turn: GrokTurn.speech_stopped(conversation.turn),
         utterances: Utterances.speech_stopped(conversation.utterances, item_id),
         vad_left: ticks(Limits.speech_end_grace_ms())
     }}
  end

  defp on({:user_transcript, item_id, text} = event, conversation) do
    {offsets, released, utterances} = Utterances.transcript(conversation.utterances, item_id)
    said = if String.trim(text) == "", do: [], else: [report(event, offsets)]
    {said ++ Enum.map(released, &reached_report/1), %{conversation | utterances: utterances}}
  end

  # Any response that starts ends the wait for one asked for (`GrokTurn`).
  defp on({:response_created, response_id, metadata}, conversation) do
    turn = GrokTurn.response_created(conversation.turn, response_id, metadata)
    {[], %{conversation | turn: turn, vad_left: nil, continuation: nil}}
  end

  defp on({:audio_delta, response_id, item_id, index, audio}, conversation) do
    part = %{response_id: response_id, item_id: item_id, content_index: index}

    if GrokTurn.fenced?(conversation.turn, response_id),
      do: {[], conversation},
      else: queued(conversation, Playout.audio(conversation.playout, part, audio))
  end

  defp on({:assistant_transcript_delta, response_id, _item_id, _text} = event, conversation) do
    if GrokTurn.fenced?(conversation.turn, response_id),
      do: {[], conversation},
      else: queued(conversation, Playout.marker(conversation.playout, {:said, event}))
  end

  defp on({:function_call, call}, conversation), do: function_call(conversation, call)

  defp on({:response_done, response_id, _status, _usage}, conversation) do
    {[],
     %{
       conversation
       | playout: Playout.response_done(conversation.playout, response_id),
         turn: GrokTurn.response_done(conversation.turn, response_id)
     }}
  end

  defp on({:error, _error} = event, conversation),
    do: {[report(event, @no_offsets)], conversation}

  defp on(_not_the_conversation, conversation), do: {[], conversation}

  # The worker hears the called party begin an utterance before xAI has
  # transcribed a word of it: once an utterance, on an answered call.
  defp speech_started(%{answered?: true} = conversation, item_id) do
    if Utterances.started?(conversation.utterances, item_id),
      do: [],
      else: [{:report, {:remote_speech_started, %{event_id: nil}}}]
  end

  defp speech_started(_unanswered, _item_id), do: []

  defp with_effects(first, {effects, conversation}), do: {first ++ effects, conversation}

  defp queued(conversation, {:ok, playout}), do: {[], %{conversation | playout: playout}}
  defp queued(conversation, {:error, :overrun}), do: {[{:end, "voice_overrun"}], conversation}

  defp queued(conversation, {:error, :invalid_audio}),
    do: {[{:warn, :invalid_audio}], conversation}

  # -- functions ---------------------------------------------------------------

  defp function_call(conversation, %{response_id: response_id, call_id: call_id} = call) do
    case GrokTurn.function_call(conversation.turn, response_id, call_id) do
      {:duplicate, _turn} -> {[], conversation}
      {:exhausted, turn} -> {[{:end, "voice_overrun"}], %{conversation | turn: turn}}
      {:too_many, turn} -> answer(%{conversation | turn: turn}, call_id, Voice.too_many_calls())
      {:ok, turn} -> run(%{conversation | turn: turn}, call)
    end
  end

  defp run(conversation, call) do
    if GrokTurn.fenced?(conversation.turn, call.response_id),
      do: answer(conversation, call.call_id, fenced_output(call)),
      else: called(conversation, call.call_id, Voice.function_call(call))
  end

  defp fenced_output(%{name: name}) do
    if name == Voice.end_call(), do: Voice.call_goes_on(), else: Voice.interrupted()
  end

  defp called(conversation, call_id, {:ok, {:delegation, _delegation} = event}),
    do: {[{:report, event}], %{conversation | pending: MapSet.put(conversation.pending, call_id)}}

  defp called(conversation, call_id, {:ok, {:finish, %{reason: reason}}}),
    do: finish(conversation, reason, call_id)

  defp called(conversation, call_id, {:refused, output}),
    do: answer(conversation, call_id, output)

  # Voicemail ends the call at once: nothing queued is played first.
  defp finish(conversation, :voicemail, call_id) do
    {_targets, _dropped, playout} = Playout.clear(conversation.playout)
    {:ok, playout} = Playout.marker(playout, {:finish, :voicemail, call_id})
    {[:clear_line], %{conversation | playout: playout}}
  end

  defp finish(conversation, reason, call_id),
    do: queued(conversation, Playout.marker(conversation.playout, {:finish, reason, call_id}))

  defp answer(conversation, call_id, output) do
    item_id = XAIRealtimeClient.new_item_id()
    event = XAIRealtimeClient.function_output_event(item_id, call_id, output)
    {[{:send, event}], answered(conversation, call_id)}
  end

  defp answered(conversation, call_id),
    do: %{conversation | turn: GrokTurn.answered(conversation.turn, call_id)}

  defp owe(conversation), do: %{conversation | turn: GrokTurn.owe(conversation.turn)}

  # -- barge-in ----------------------------------------------------------------

  defp barge_in(conversation) do
    {targets, dropped, playout} = Playout.clear(conversation.playout)

    turn =
      Enum.reduce(GrokTurn.active(conversation.turn), conversation.turn, &GrokTurn.fence(&2, &1))

    cuts =
      for %{item_id: item_id, content_index: index, audio_end_ms: ms} <- targets,
          do: {:send, XAIRealtimeClient.truncate_event(item_id, index, ms)}

    {goes_on, conversation} = goes_on(%{conversation | playout: playout, turn: turn}, dropped)
    {[:clear_line | cuts] ++ goes_on, conversation}
  end

  # A finish dropped unplayed: the called party spoke over the goodbye, so the
  # conversation is not over, and the voice is told so.
  defp goes_on(conversation, dropped) do
    Enum.reduce(dropped, {[], conversation}, fn
      {:finish, _reason, call_id}, {effects, acc} ->
        {answered, acc} = answer(acc, call_id, Voice.call_goes_on())
        {effects ++ answered, acc}

      {:said, _event}, done ->
        done
    end)
  end

  # -- ticks -------------------------------------------------------------------

  defp play(nil), do: []
  defp play(frame), do: [{:play, frame}]

  defp reached_report({{:said, event}, heard_ms}),
    do: report(event, %{start_ms: heard_ms, end_ms: heard_ms})

  defp reached_report({{:finish, reason, _call_id}, _heard_ms}),
    do: {:report, {:finish, %{reason: reason, event_id: nil}}}

  defp report(event, offsets) do
    {:ok, event} = Voice.event(event, offsets)
    {:report, event}
  end

  defp count_waits(conversation), do: conversation |> count_grace() |> count_continuation()

  defp count_grace(%{vad_left: nil} = conversation), do: conversation

  defp count_grace(%{vad_left: 1} = conversation),
    do: %{conversation | vad_left: nil, turn: GrokTurn.vad_grace_over(conversation.turn)}

  defp count_grace(%{vad_left: left} = conversation), do: %{conversation | vad_left: left - 1}

  defp count_continuation(%{continuation: nil} = conversation), do: {[], conversation}

  defp count_continuation(%{continuation: {id, 1}} = conversation) do
    conversation = %{conversation | continuation: nil}

    if GrokTurn.requested(conversation.turn) == id,
      do: not_started(conversation),
      else: {[], conversation}
  end

  defp count_continuation(%{continuation: {id, left}} = conversation),
    do: {[], %{conversation | continuation: {id, left - 1}}}

  # Asked again while `GrokTurn` allows it; given up after that.
  defp not_started(conversation) do
    case GrokTurn.request_failed(conversation.turn) do
      {:retry, turn} -> {[], %{conversation | turn: turn}}
      {:gave_up, turn} -> {[{:warn, :continuation_not_started}], %{conversation | turn: turn}}
    end
  end

  # The one place a continuation is asked for.
  defp continue({effects, conversation}) do
    if GrokTurn.due?(conversation.turn, Playout.drained?(conversation.playout)) do
      {id, turn} = GrokTurn.request(conversation.turn)
      asked = {:send, response_create(conversation, id)}
      wait = {id, ticks(Limits.continuation_wait_ms())}
      {effects ++ [asked], %{conversation | turn: turn, continuation: wait}}
    else
      {effects, conversation}
    end
  end

  # The reply owed for the opening says it under the session's instructions
  # followed by it; any other continuation reads the session's own.
  defp response_create(conversation, id) do
    if GrokTurn.greeting?(conversation.turn),
      do: Voice.opening_event(id, conversation.instructions, conversation.opening),
      else: XAIRealtimeClient.response_create_event(id)
  end

  defp ticks(ms), do: div(ms, Playout.frame_ms())
end
