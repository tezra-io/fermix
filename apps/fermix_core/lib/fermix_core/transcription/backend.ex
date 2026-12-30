defmodule FermixCore.Transcription.Backend do
  @moduledoc """
  Behaviour for a single speech-to-text backend.

  Mirrors `FermixCore.Tools.Media.Backend`'s capability-declaration stance: a
  backend states in `capabilities/0` whether it speaks streaming and whether it
  runs on-device, and the caller dispatches on that declared fact rather than a
  runtime try/fallback. `transcribe/2` (batch file → text) is the only required
  call; `open_stream/2` is `@optional_callbacks` and is required only of a
  backend whose `capabilities().streaming?` is true.

  `FermixCore.Transcription.open_stream/2` is what reads that declaration: a
  streaming backend (Deepgram and xAI natively, the local sidecar on-device)
  gets its own `open_stream/2`, and a batch-only backend is wrapped by
  `FermixCore.Transcription.ChunkedStream`, which segments pushed audio and
  drives `transcribe/2` file by file. Either way the caller talks to one
  session contract — the messages, lifecycle, and error vocabulary documented in
  `FermixCore.Transcription.StreamSession`.

  `live?` is a third fact: whether the backend can send words while they are
  still being spoken. `FermixCore.Transcription.open_live/2` reads it, and a
  backend that cannot is refused there, never wrapped: text that arrives an
  utterance at a time is not live.

  `waits?` is a fourth, which only a backend that is so states: whether a live
  session can be opened before anybody speaks and wait for them, as
  `FermixCore.Transcription.StreamSession` describes under a stream that waits.
  """

  @typedoc """
  What a backend can do: whether it speaks streaming, whether it runs
  on-device, whether it can send words as they are spoken, and whether a session
  that will can be opened ahead of them.
  """
  @type capabilities :: %{
          required(:streaming?) => boolean(),
          required(:local?) => boolean(),
          required(:live?) => boolean(),
          optional(:waits?) => boolean()
        }

  @callback name() :: atom()
  @callback configured?(opts :: keyword()) :: :ok | {:error, term()}
  @callback capabilities() :: capabilities()
  @callback transcribe(path :: String.t(), opts :: keyword()) ::
              {:ok, String.t()} | {:error, term()}

  @doc """
  Streaming entrypoint (required only when `capabilities().streaming?`). Starts a
  session process that accepts pushed s16le/16 kHz/mono PCM and sends transcript
  segments to `consumer`, per `FermixCore.Transcription.StreamSession`.
  """
  @callback open_stream(consumer :: pid(), opts :: keyword()) ::
              {:ok, pid()} | {:error, term()}

  @doc """
  Live entrypoint (required only when `capabilities().live?`): a session of the
  same contract as `open_stream/2`'s, which also sends words before they are
  settled (`final?: false`). The model is the backend's own for live use where
  it has one, whatever model voice notes use. A backend whose
  `capabilities().waits?` is true takes `wait?: true` in `opts`: the session
  waits for `FermixCore.Transcription.StreamSession.begin/1`.
  """
  @callback open_live(consumer :: pid(), opts :: keyword()) ::
              {:ok, pid()} | {:error, term()}

  @doc """
  What `open_live/2` would connect with now, its address and its key, as a digest
  (required only when `capabilities().waits?`). Two that are equal are the same
  connection; neither says what is in it.
  """
  @callback live_settings(opts :: keyword()) :: {:ok, binary()} | {:error, term()}

  @optional_callbacks open_stream: 2, open_live: 2, live_settings: 1
end
