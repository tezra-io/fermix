defmodule FermixCore.Realtime.OpenAILiveRtc.Protocol do
  @moduledoc """
  The codec of the `fermix-webrtc` helper protocol: the ops the daemon writes
  to the helper's stdin and the events the helper writes to its stdout, one
  compact JSON object per line.

  The contract is `fermix_core/priv/webrtc_helper/PROTOCOL.md` and its
  fixtures, which the `tezra-io/fermix-webrtc` repository vendors byte for
  byte; this revision was drafted there and adopted here unchanged, and the
  contract test holds the codec to it. Pure: `Realtime.OpenAILiveRtc` owns the
  helper process.

  Every op is checked before it is written, because a value the helper would
  refuse ends the call with `bad_request`: the SDP is 1 to 65,536 bytes, a
  payload is one JSON object of at most 256,000 bytes, microphone audio is
  whole samples of 2 to 16,384 bytes, and a picture is a JPEG the helper
  decodes (`Realtime.JpegSides`, at most 61,440 bytes) whose own sides are the
  ones named. Audio and pictures are handed over as bytes and written as
  canonical base64 here. A refusal names the field, never its value.

  Every event is read as strictly as the protocol states it: an unknown event,
  an unknown, missing or repeated field, a value of the wrong type, out of its
  range or a `hello` of another `protocol_version` is an error that names the
  event and the field, and never carries the value. A `received` payload is
  handed on as the plain map Jason would decode it to (a member written twice
  keeps its last value, as the WebSocket client reads one), and the voice's
  audio as the base64 the helper wrote, checked to be exactly 960 bytes.
  """

  alias FermixCore.Realtime.JpegSides

  @protocol_version 1
  @max_line_bytes 262_144
  @max_payload_bytes 256_000
  @max_sdp_bytes 65_536
  @max_text_bytes 512
  @voice_pcm_bytes 960
  @max_mic_bytes 16_384
  @max_jpeg_bytes 61_440
  @max_side 4_096
  @jpeg_magic <<0xFF, 0xD8, 0xFF>>

  @ops ~w(open answer send audio picture picture_off close)
  # Each event's required fields, then its optional ones.
  @event_fields %{
    "hello" => {~w(protocol_version helper_version), []},
    "offer" => {~w(sdp), []},
    "connected" => {[], []},
    "received" => {~w(payload), []},
    "audio" => {~w(pcm), []},
    "failed" => {~w(reason), ~w(detail)},
    "log" => {~w(level message), []},
    "error" => {~w(code message), []}
  }
  @event_atoms Map.new(@event_fields, fn {name, _fields} -> {name, String.to_atom(name)} end)
  @field_atoms @event_fields
               |> Map.values()
               |> Enum.flat_map(fn {required, optional} -> required ++ optional end)
               |> Map.new(&{&1, String.to_atom(&1)})

  @failures ~w(answer_refused connect_timeout ice_failed dtls_failed channel_closed
               connection_lost bad_event encoder_failed audio_codec_failed)a
  @failure_atoms Map.new(@failures, &{Atom.to_string(&1), &1})
  @log_levels %{"info" => :info, "warn" => :warn}
  @error_codes %{"bad_request" => :bad_request, "internal" => :internal}

  @typedoc "A value of an op the codec refused to write, by the op's field."
  @type field :: :video | :sdp | :payload | :pcm | :jpeg | :width | :height

  @typedoc "Why an op was not written: the field it refused, or a line past the protocol's bound."
  @type refusal :: {:invalid, field()} | :line_too_long

  @type event_name ::
          :hello | :offer | :connected | :received | :audio | :failed | :log | :error

  @typedoc "Why a line the helper wrote is not an event: never the line or a value in it."
  @type decode_error ::
          :line_too_long
          | :not_json
          | :not_an_event
          | :unknown_event
          | {:unknown_field, event_name()}
          | {:repeated_field, event_name()}
          | {:missing_field, event_name(), atom()}
          | {:invalid_field, event_name(), atom()}

  @typedoc "Why the helper's connection failed (`failed`'s `reason`)."
  @type failure ::
          :answer_refused
          | :connect_timeout
          | :ice_failed
          | :dtls_failed
          | :channel_closed
          | :connection_lost
          | :bad_event
          | :encoder_failed
          | :audio_codec_failed

  @typedoc "One event the helper wrote, decoded and checked."
  @type event ::
          {:hello, String.t()}
          | {:offer, String.t()}
          | :connected
          | {:received, map()}
          | {:audio, String.t()}
          | {:failed, failure(), String.t() | nil}
          | {:log, :info | :warn, String.t()}
          | {:error, :bad_request | :internal, String.t()}

  @doc "The protocol's `protocol_version`, the one `hello` must declare."
  @spec protocol_version() :: pos_integer()
  def protocol_version, do: @protocol_version

  @doc "The longest line in either direction, its newline not counted."
  @spec max_line_bytes() :: pos_integer()
  def max_line_bytes, do: @max_line_bytes

  @doc "The most bytes a `send` or `received` payload may take, as written."
  @spec max_payload_bytes() :: pos_integer()
  def max_payload_bytes, do: @max_payload_bytes

  @doc "The most microphone audio one `audio` op carries, in bytes."
  @spec max_mic_bytes() :: pos_integer()
  def max_mic_bytes, do: @max_mic_bytes

  @doc "The ops the codec writes, by their wire names."
  @spec ops() :: [String.t(), ...]
  def ops, do: @ops

  @doc "The events the codec reads, by their wire names."
  @spec events() :: [String.t(), ...]
  def events, do: Map.keys(@event_fields)

  @doc "The reasons a `failed` event may give."
  @spec failure_reasons() :: [failure(), ...]
  def failure_reasons, do: @failures

  # -- ops ---------------------------------------------------------------------

  @doc "The `open` op: build the connection, with a video transceiver when `video?`."
  @spec open(term()) :: {:ok, iodata()} | {:error, refusal()}
  def open(video?) do
    with :ok <- check(:video, is_boolean(video?)),
         do: line(Jason.OrderedObject.new([{"op", "open"}, {"video", video?}]))
  end

  @doc "The `answer` op: OpenAI's answer to the helper's offer, as its `transport.sdp` gave it."
  @spec answer(term()) :: {:ok, iodata()} | {:error, refusal()}
  def answer(sdp) do
    with :ok <- check(:sdp, sdp?(sdp)),
         do: line(Jason.OrderedObject.new([{"op", "answer"}, {"sdp", sdp}]))
  end

  @doc """
  The `send` op: one client event for the event channel. `payload` is a map
  (atom or string keys) or a `Jason.OrderedObject`, written compact with its
  members in the order it holds them.
  """
  @spec send(term()) :: {:ok, iodata()} | {:error, refusal()}
  def send(payload) do
    with {:ok, json} <- payload_json(payload),
         do: line([~s({"op":"send","payload":), json, ?}])
  end

  @doc "The `audio` op: microphone audio, whole PCM16 samples, 2 to 16,384 bytes."
  @spec audio(term()) :: {:ok, iodata()} | {:error, refusal()}
  def audio(pcm) do
    with :ok <- check(:pcm, mic_pcm?(pcm)),
         do: line(Jason.OrderedObject.new([{"op", "audio"}, {"pcm", Base.encode64(pcm)}]))
  end

  @doc """
  The `picture` op: the newest still and its own sides. A JPEG the helper
  would not decode, or sides that are not the JPEG's own, is refused.
  """
  @spec picture(term(), term(), term()) :: {:ok, iodata()} | {:error, refusal()}
  def picture(jpeg, width, height) do
    with {:ok, {own_width, own_height}} <- jpeg_sides(jpeg),
         :ok <- check(:width, side?(width) and width == own_width),
         :ok <- check(:height, side?(height) and height == own_height) do
      line(
        Jason.OrderedObject.new([
          {"op", "picture"},
          {"jpeg", Base.encode64(jpeg)},
          {"width", width},
          {"height", height}
        ])
      )
    end
  end

  @doc "The `picture_off` op."
  @spec picture_off() :: iodata()
  def picture_off, do: ~s({"op":"picture_off"}\n)

  @doc "The `close` op."
  @spec close() :: iodata()
  def close, do: ~s({"op":"close"}\n)

  defp check(_field, true), do: :ok
  defp check(field, false), do: {:error, {:invalid, field}}

  defp sdp?(sdp), do: text?(sdp, 1, @max_sdp_bytes)

  defp mic_pcm?(pcm),
    do: is_binary(pcm) and byte_size(pcm) in 2..@max_mic_bytes and rem(byte_size(pcm), 2) == 0

  defp side?(side), do: is_integer(side) and side in 1..@max_side

  defp jpeg_sides(@jpeg_magic <> _rest = jpeg) when byte_size(jpeg) <= @max_jpeg_bytes do
    case JpegSides.read(jpeg) do
      {:ok, sides} -> {:ok, sides}
      :error -> {:error, {:invalid, :jpeg}}
    end
  end

  defp jpeg_sides(_jpeg), do: {:error, {:invalid, :jpeg}}

  # A payload is one JSON object: a struct other than an ordered object is not.
  defp payload_json(%Jason.OrderedObject{} = payload), do: encode_payload(payload)

  defp payload_json(payload) when is_map(payload) and not is_struct(payload),
    do: encode_payload(payload)

  defp payload_json(_payload), do: {:error, {:invalid, :payload}}

  defp encode_payload(payload) do
    case Jason.encode_to_iodata(payload) do
      {:ok, json} ->
        if IO.iodata_length(json) <= @max_payload_bytes,
          do: {:ok, json},
          else: {:error, {:invalid, :payload}}

      {:error, _not_encodable} ->
        {:error, {:invalid, :payload}}
    end
  end

  defp line(object) do
    json = if is_list(object), do: object, else: Jason.encode_to_iodata!(object)

    if IO.iodata_length(json) <= @max_line_bytes,
      do: {:ok, [json, ?\n]},
      else: {:error, :line_too_long}
  end

  # -- events ------------------------------------------------------------------

  @doc "Decodes and checks one line the helper wrote, its newline not included."
  @spec decode_event(binary()) :: {:ok, event()} | {:error, decode_error()}
  def decode_event(line) when is_binary(line) and byte_size(line) > @max_line_bytes,
    do: {:error, :line_too_long}

  def decode_event(line) when is_binary(line) do
    with {:ok, frame, written} <- json_object(line),
         {:ok, name, fields} <- known_event(frame),
         :ok <- once_each(name, frame, written),
         :ok <- exact_fields(name, frame, fields) do
      event(name, frame)
    end
  end

  # Decoded with its keys in order, so a key written twice is seen before a
  # map would keep one of its values (`once_each/3`).
  defp json_object(line) do
    case Jason.decode(line, objects: :ordered_objects) do
      {:ok, %Jason.OrderedObject{values: pairs}} -> {:ok, Map.new(pairs), length(pairs)}
      {:ok, _not_an_object} -> {:error, :not_an_event}
      {:error, %Jason.DecodeError{}} -> {:error, :not_json}
    end
  end

  defp known_event(%{"event" => name}) when is_map_key(@event_fields, name),
    do: {:ok, Map.fetch!(@event_atoms, name), Map.fetch!(@event_fields, name)}

  defp known_event(%{"event" => name}) when is_binary(name), do: {:error, :unknown_event}
  defp known_event(_frame), do: {:error, :not_an_event}

  defp once_each(_name, frame, written) when map_size(frame) == written, do: :ok
  defp once_each(name, _frame, _written), do: {:error, {:repeated_field, name}}

  defp exact_fields(name, frame, {required, optional}) do
    keys = frame |> Map.delete("event") |> Map.keys()

    case {required -- keys, keys -- (required ++ optional)} do
      {[], []} ->
        :ok

      {[missing | _], _unknown} ->
        {:error, {:missing_field, name, Map.fetch!(@field_atoms, missing)}}

      {[], _unknown} ->
        {:error, {:unknown_field, name}}
    end
  end

  defp event(:hello, %{"protocol_version" => version, "helper_version" => helper}) do
    with :ok <- field(:hello, :protocol_version, version === @protocol_version),
         :ok <- field(:hello, :helper_version, text?(helper, 1, @max_line_bytes)),
         do: {:ok, {:hello, helper}}
  end

  defp event(:offer, %{"sdp" => sdp}) do
    with :ok <- field(:offer, :sdp, sdp?(sdp)), do: {:ok, {:offer, sdp}}
  end

  defp event(:connected, _frame), do: {:ok, :connected}

  defp event(:received, %{"payload" => %Jason.OrderedObject{} = payload}) do
    with :ok <- field(:received, :payload, payload_size?(payload)),
         do: {:ok, {:received, plain(payload)}}
  end

  defp event(:received, _frame), do: {:error, {:invalid_field, :received, :payload}}

  defp event(:audio, %{"pcm" => pcm}) do
    with :ok <- field(:audio, :pcm, voice_pcm?(pcm)), do: {:ok, {:audio, pcm}}
  end

  defp event(:failed, %{"reason" => reason} = frame) do
    with {:ok, reason} <- one_of(:failed, :reason, @failure_atoms, reason),
         {:ok, detail} <- detail(frame),
         do: {:ok, {:failed, reason, detail}}
  end

  defp event(:log, %{"level" => level, "message" => message}) do
    with {:ok, level} <- one_of(:log, :level, @log_levels, level),
         :ok <- field(:log, :message, text?(message, 0, @max_text_bytes)),
         do: {:ok, {:log, level, message}}
  end

  defp event(:error, %{"code" => code, "message" => message}) do
    with {:ok, code} <- one_of(:error, :code, @error_codes, code),
         :ok <- field(:error, :message, text?(message, 0, @max_text_bytes)),
         do: {:ok, {:error, code, message}}
  end

  # The payload as written, but for the whitespace between its tokens.
  defp payload_size?(payload),
    do: IO.iodata_length(Jason.encode_to_iodata!(payload)) <= @max_payload_bytes

  defp plain(%Jason.OrderedObject{values: pairs}),
    do: Map.new(pairs, fn {key, value} -> {key, plain(value)} end)

  defp plain(list) when is_list(list), do: Enum.map(list, &plain/1)
  defp plain(value), do: value

  # Exactly 960 bytes is 1,280 characters of base64 with no padding, so a
  # string that decodes to them is canonical.
  defp voice_pcm?(pcm) when is_binary(pcm) do
    case Base.decode64(pcm) do
      {:ok, bytes} -> byte_size(bytes) == @voice_pcm_bytes
      :error -> false
    end
  end

  defp voice_pcm?(_pcm), do: false

  defp detail(%{"detail" => detail}) do
    with :ok <- field(:failed, :detail, text?(detail, 1, @max_text_bytes)), do: {:ok, detail}
  end

  defp detail(_frame), do: {:ok, nil}

  defp field(_event, _field, true), do: :ok
  defp field(event, field, false), do: {:error, {:invalid_field, event, field}}

  defp one_of(event, field, values, value) do
    case values do
      %{^value => atom} -> {:ok, atom}
      _other -> {:error, {:invalid_field, event, field}}
    end
  end

  defp text?(text, min, max),
    do: is_binary(text) and byte_size(text) in min..max and String.valid?(text)
end
