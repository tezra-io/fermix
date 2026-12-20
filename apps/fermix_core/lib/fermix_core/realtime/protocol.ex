defmodule FermixCore.Realtime.Protocol do
  @moduledoc """
  Newline-delimited JSON protocol for the local Realtime voice socket.

  This module is the single source of truth for the wire contract between the
  daemon and the FermixPet companion. The canonical, machine-readable export of
  the contract lives beside it under `priv/realtime/` (`PROTOCOL.md`,
  `protocol.schema.json`, and the golden `fixtures/*.jsonl`); a downstream
  consumer such as `fermix-macos` vendors those pinned by checksum instead of
  hand-copying the shapes. `protocol_contract_test.exs` asserts the exports
  never drift from the values below.

  ## Versioning

  A connection opens with a mandatory handshake: the client sends `client_hello`
  carrying its `protocol_version`; the daemon replies `server_hello` with the
  inclusive `{min_version, max_version}` range it supports (every version a
  released companion may still speak). Each side connects only if its version
  falls inside the other's range; otherwise it refuses and reports which side
  must update. See `PROTOCOL.md` for the state machine and the rollout order.

  Version 2 adds the Live engine's frames (`task_cancel`, `call_ready`,
  `caption`, `task`). Version 3 adds the Grok engine's playback feedback
  (`playback_id` on `audio_delta`, `playback_progress`). Version 4 adds the
  phone's camera (M87): `client_hello`'s optional `camera` flag, which says
  whether the endpoint has one, and the `camera` object that turns it on and
  off (`CallClient` decides who may send it). Version 5 adds the call that
  ends itself (M96): `call_ended`, a normal end the daemon starts, today when
  the owner says goodbye; only a peer at 5 or later is given one. Version 6
  adds the Mac's camera and screen (M117): `client_hello`'s optional `screen`
  flag, the `screen` object that turns it on and off as `camera` does, `frame`,
  one JPEG still on this wire (its bounds the phone's `call_frame` has), and
  `call_ready`'s `seen_by`. Version 7 adds window control in a call (M119):
  `client_hello`'s optional `window_control` flag, which says the app has the
  window picker, `call_ready`'s `window_control`, and `window_list` and
  `window_control` both ways (`CallClient` decides who may send them, the
  call's `WindowControl` answers them). An older companion is
  still served for the engines it can render; a call whose engine needs a newer
  version refuses it at `call_start` with `update_required` (the rule lives in
  `CallClient`, the one place that knows both the peer's version and the
  configured engine).
  """

  alias FermixCore.Realtime.Config

  # Bumped in lockstep with any wire-shape change.
  @protocol_version 7
  # A literal, not derived from the version: a v1 companion still runs the
  # Realtime engine, and the N/N-1 window this once was would have dropped it
  # silently at v3. Raising the floor is a release decision of its own.
  @min_supported_version 1

  @client_events ~w(client_hello call_start audio_chunk interrupt mute call_stop task_cancel playback_progress camera screen frame window_list window_control)
  @server_events ~w(server_hello state audio_delta transcript_delta assistant_text_delta assistant_text_done tool_event usage error playback_stop call_ready caption task call_ended window_list window_control)

  # One call per home (`CallLease`): a `call_start` while another call is up or
  # still settling, on any engine and from any endpoint, is refused with this
  # `error.reason`.
  @call_in_progress "call_in_progress"

  # The wire's bound on a `playback_id`. The daemon mints the id and the
  # companion echoes it back in `playback_progress`.
  @playback_id_max_bytes 64

  # A `frame`'s bounds (v6), the ones the phone's `call_frame` has
  # (`priv/mobile/PROTOCOL.md`): one JPEG of 1 byte to 60 KiB, opening with
  # its start-of-image marker and the next marker's first byte, whose sides are
  # 1 to 4,096 pixels.
  @frame_max_jpeg_bytes 60 * 1_024
  @frame_max_side 4_096
  @jpeg_magic <<0xFF, 0xD8, 0xFF>>
  @frame_sources %{"camera" => :camera, "screen" => :screen}

  # The bound on a `window_control`'s `window_id` (v7). The daemon mints the
  # id for one list and the app echoes it back.
  @window_id_max_bytes 32

  # The longest line the wire reads: a `frame` whose JPEG is at its bound. Its
  # base64 is 4 bytes for every 3, and an encoder may escape each `/` in it as
  # `\/` (Apple's JSONEncoder does by default), which at worst doubles it; 1 KiB
  # holds the other fields. Every other event is far shorter, and an
  # `audio_chunk` is held to `max_chunk_bytes` once decoded.
  @max_line_bytes 2 * 4 * div(@frame_max_jpeg_bytes + 2, 3) + 1_024

  @type event :: %{type: String.t(), payload: map()}

  @doc "The daemon's current wire protocol version."
  @spec protocol_version() :: pos_integer()
  def protocol_version, do: @protocol_version

  @doc "The most bytes a `frame`'s JPEG may decode to (v6): the phone's `call_frame` bound."
  @spec frame_max_jpeg_bytes() :: pos_integer()
  def frame_max_jpeg_bytes, do: @frame_max_jpeg_bytes

  @doc "The most bytes a `window_control`'s `window_id` may hold (v7): the daemon mints it."
  @spec window_id_max_bytes() :: pos_integer()
  def window_id_max_bytes, do: @window_id_max_bytes

  @doc """
  The most bytes one line may hold before its newline: a longer one is
  refused with `line_too_large` and the connection closes. Sized from the
  `frame` bound (v6).
  """
  @spec max_line_bytes() :: pos_integer()
  def max_line_bytes, do: @max_line_bytes

  @doc """
  The `error.reason` that refuses a `call_start` while another call is up or
  still settling, on any engine and from any endpoint; the frame's `held_by`
  names the endpoint holding it. Terminal: the connection closes after it.
  """
  @spec call_in_progress() :: String.t()
  def call_in_progress, do: @call_in_progress

  @doc "Inclusive `{min, max}` protocol versions the daemon accepts."
  @spec supported_version_range() :: {pos_integer(), pos_integer()}
  def supported_version_range, do: {@min_supported_version, @protocol_version}

  @doc "The client event names this protocol accepts."
  @spec client_events() :: [String.t()]
  def client_events, do: @client_events

  @doc "The server event names this protocol emits."
  @spec server_events() :: [String.t()]
  def server_events, do: @server_events

  @doc """
  Negotiate a client's `protocol_version` against the daemon's supported range.

  Returns `:ok` when the client is in range, `{:error, :client_too_old}` when the
  client must update, and `{:error, :client_too_new}` when the daemon must update.
  """
  @spec negotiate(integer()) :: :ok | {:error, :client_too_old | :client_too_new}
  def negotiate(client_version) when is_integer(client_version) do
    {min, max} = supported_version_range()

    cond do
      client_version < min -> {:error, :client_too_old}
      client_version > max -> {:error, :client_too_new}
      true -> :ok
    end
  end

  @doc """
  The daemon's answer to a `client_hello` at `client_version`: `server_hello`
  with the range it accepts, or the refusal that names which side must update,
  after which the adapter closes. Every adapter speaking this wire answers the
  handshake with it: the Unix socket, and the phone's call channel.
  """
  @spec hello_reply(integer()) :: {:ok, map()} | {:error, map()}
  def hello_reply(client_version) when is_integer(client_version) do
    {min, max} = supported_version_range()

    case negotiate(client_version) do
      :ok ->
        {:ok, %{type: "server_hello", min_version: min, max_version: max}}

      {:error, direction} ->
        {:error,
         %{
           type: "error",
           reason: "unsupported_protocol_version",
           direction: Atom.to_string(direction),
           client_version: client_version,
           min_version: min,
           max_version: max
         }}
    end
  end

  @spec decode_client_event(String.t(), Config.t()) :: {:ok, event()} | {:error, term()}
  def decode_client_event(line, %Config{} = config) when is_binary(line) do
    with {:ok, decoded} <- decode_json(line),
         {:ok, type} <- fetch_type(decoded),
         :ok <- validate_client_type(type),
         {:ok, payload} <- payload_for(type, decoded, config) do
      {:ok, %{type: type, payload: payload}}
    end
  end

  @spec encode_server_event(String.t(), map()) :: {:ok, String.t()} | {:error, term()}
  def encode_server_event(type, payload) when is_binary(type) and is_map(payload) do
    if type in @server_events do
      {:ok, Jason.encode!(Map.put(payload, "type", type)) <> "\n"}
    else
      {:error, {:unknown_server_event, type}}
    end
  end

  defp decode_json(line) do
    case Jason.decode(line) do
      {:ok, %{} = decoded} -> {:ok, decoded}
      {:ok, _other} -> {:error, :invalid_event}
      {:error, _reason} -> {:error, :invalid_json}
    end
  end

  defp fetch_type(%{"type" => type}) when is_binary(type) and type != "", do: {:ok, type}
  defp fetch_type(_decoded), do: {:error, :missing_type}

  defp validate_client_type(type) do
    if type in @client_events do
      :ok
    else
      {:error, {:unknown_event, type}}
    end
  end

  defp payload_for("audio_chunk", decoded, config) do
    with {:ok, encoded} <- fetch_audio(decoded),
         {:ok, audio} <- decode_audio(encoded),
         :ok <- validate_audio_size(audio, config.max_chunk_bytes) do
      {:ok, %{"audio" => audio}}
    end
  end

  defp payload_for("client_hello", decoded, _config) do
    with {:ok, version} <- fetch_protocol_version(decoded),
         {:ok, camera?} <- fetch_hello_flag(decoded, "camera", :invalid_camera),
         {:ok, screen?} <- fetch_hello_flag(decoded, "screen", :invalid_screen),
         {:ok, picker?} <- fetch_hello_flag(decoded, "window_control", :invalid_window_control) do
      {:ok,
       %{
         "protocol_version" => version,
         "camera" => camera?,
         "screen" => screen?,
         "window_control" => picker?
       }}
    end
  end

  defp payload_for("window_list", _decoded, _config), do: {:ok, %{}}

  defp payload_for("window_control", %{"on" => true, "window_id" => id}, _config)
       when is_binary(id) and id != "" and byte_size(id) <= @window_id_max_bytes,
       do: {:ok, %{"on" => true, "window_id" => id}}

  defp payload_for("window_control", %{"on" => false}, _config), do: {:ok, %{"on" => false}}

  defp payload_for("window_control", _decoded, _config), do: {:error, :invalid_window_control}

  defp payload_for("camera", %{"on" => on?}, _config) when is_boolean(on?),
    do: {:ok, %{"on" => on?}}

  defp payload_for("camera", _decoded, _config), do: {:error, :invalid_camera}

  defp payload_for("screen", %{"on" => on?}, _config) when is_boolean(on?),
    do: {:ok, %{"on" => on?}}

  defp payload_for("screen", _decoded, _config), do: {:error, :invalid_screen}

  defp payload_for("frame", decoded, _config) do
    with {:ok, source} <- fetch_frame_source(decoded),
         {:ok, jpeg} <- fetch_frame_jpeg(decoded),
         {:ok, width} <- fetch_frame_side(decoded, "width"),
         {:ok, height} <- fetch_frame_side(decoded, "height"),
         {:ok, captured_ms} <- fetch_captured_ms(decoded) do
      {:ok,
       %{
         "source" => source,
         "jpeg" => jpeg,
         "width" => width,
         "height" => height,
         "captured_ms" => captured_ms
       }}
    end
  end

  defp payload_for("task_cancel", decoded, _config) do
    case Map.get(decoded, "delegation_id") do
      id when is_binary(id) and id != "" -> {:ok, %{"delegation_id" => id}}
      _other -> {:error, :missing_delegation_id}
    end
  end

  defp payload_for("playback_progress", decoded, _config) do
    with {:ok, playback_id} <- fetch_playback_id(decoded),
         {:ok, played_ms} <- fetch_played_ms(decoded),
         {:ok, drained?} <- fetch_drained(decoded) do
      {:ok, %{"playback_id" => playback_id, "played_ms" => played_ms, "drained" => drained?}}
    end
  end

  defp payload_for("interrupt", decoded, _config) do
    case Map.get(decoded, "audio_end_ms") do
      nil -> {:ok, Map.delete(decoded, "type")}
      value when is_integer(value) and value >= 0 -> {:ok, Map.delete(decoded, "type")}
      _other -> {:error, :invalid_audio_end_ms}
    end
  end

  defp payload_for(_type, decoded, _config), do: {:ok, Map.delete(decoded, "type")}

  defp fetch_protocol_version(decoded) do
    case Map.get(decoded, "protocol_version") do
      version when is_integer(version) and version > 0 -> {:ok, version}
      nil -> {:error, :missing_protocol_version}
      _other -> {:error, :invalid_protocol_version}
    end
  end

  # Whether the endpoint has a camera (v4) or a screen (v6) it can share, or
  # the app has the window picker (v7). A hello that says nothing of one,
  # every older peer's, has none.
  defp fetch_hello_flag(decoded, field, invalid) do
    case Map.get(decoded, field, false) do
      flag? when is_boolean(flag?) -> {:ok, flag?}
      _other -> {:error, invalid}
    end
  end

  defp fetch_frame_source(decoded) do
    case Map.fetch(@frame_sources, Map.get(decoded, "source")) do
      {:ok, source} -> {:ok, source}
      :error -> {:error, :invalid_frame}
    end
  end

  # Decoded before it is measured, so the bound is on the JPEG itself, as the
  # phone's `call_frame` bounds its raw bytes.
  defp fetch_frame_jpeg(%{"jpeg" => encoded}) when is_binary(encoded) do
    case Base.decode64(encoded) do
      {:ok, jpeg} when byte_size(jpeg) > @frame_max_jpeg_bytes -> {:error, :frame_too_large}
      {:ok, @jpeg_magic <> _rest = jpeg} -> {:ok, jpeg}
      _not_a_jpeg -> {:error, :invalid_frame}
    end
  end

  defp fetch_frame_jpeg(_decoded), do: {:error, :invalid_frame}

  defp fetch_frame_side(decoded, field) do
    case Map.get(decoded, field) do
      side when is_integer(side) and side in 1..@frame_max_side -> {:ok, side}
      _other -> {:error, :invalid_frame}
    end
  end

  defp fetch_captured_ms(decoded) do
    case Map.get(decoded, "captured_ms") do
      nil -> {:ok, nil}
      ms when is_integer(ms) and ms >= 0 -> {:ok, ms}
      _other -> {:error, :invalid_frame}
    end
  end

  defp fetch_playback_id(%{"playback_id" => id})
       when is_binary(id) and id != "" and byte_size(id) <= @playback_id_max_bytes,
       do: {:ok, id}

  defp fetch_playback_id(_decoded), do: {:error, :missing_playback_id}

  defp fetch_played_ms(%{"played_ms" => ms}) when is_integer(ms) and ms >= 0, do: {:ok, ms}
  defp fetch_played_ms(_decoded), do: {:error, :invalid_played_ms}

  defp fetch_drained(%{"drained" => drained?}) when is_boolean(drained?), do: {:ok, drained?}
  defp fetch_drained(_decoded), do: {:error, :invalid_drained}

  defp fetch_audio(%{"audio" => audio}) when is_binary(audio) and audio != "", do: {:ok, audio}
  defp fetch_audio(_decoded), do: {:error, :missing_audio}

  defp decode_audio(encoded) do
    case Base.decode64(encoded) do
      {:ok, audio} -> {:ok, audio}
      :error -> {:error, :invalid_audio_base64}
    end
  end

  defp validate_audio_size(audio, max_bytes) do
    size = byte_size(audio)

    if size <= max_bytes do
      :ok
    else
      {:error, {:chunk_too_large, size, max_bytes}}
    end
  end
end
