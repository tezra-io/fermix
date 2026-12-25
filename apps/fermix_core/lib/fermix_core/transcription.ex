defmodule FermixCore.Transcription do
  @moduledoc """
  Speech-to-text engine: dispatches an audio file to the configured backend.

  The active backend is resolved from `[fermix_core.transcription] backend` (a
  name string like `"openai"`) through `FermixCore.Transcription.Registry`, which
  fails loud on an unknown name — there is no keyless degrade path.

  Channel-agnostic. The ingress orchestration that decides *when* to transcribe
  an inbound message — detecting an audio attachment, downloading it through the
  channel, and forwarding the transcript — lives in
  `FermixChannels.Gateway.Transcription`.
  """

  alias FermixCore.Transcription.ChunkedStream
  alias FermixCore.Transcription.Registry

  @typedoc "A backend name atom and its module, as resolved from config."
  @type active :: {name :: atom(), module :: module()}

  @typedoc """
  Why there is no live stream to open: the chosen backend has no key, or cannot
  go live, each naming it; or no backend is chosen that Fermix knows.
  """
  @type not_live_ready ::
          {:not_configured, atom()} | {:not_live, atom()} | :no_backend

  @doc """
  Transcribes `path` through the active backend.

  `opts[:backend]` is a test/DI seam: when present it names the backend module to
  dispatch to directly; otherwise the configured active backend is resolved. Every
  other opt (`:api_key`, `:req_options`, `:metadata`, `:auth_mode`,
  correlation ids) is forwarded to the backend unchanged.
  """
  @spec transcribe(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def transcribe(path, opts \\ []) when is_binary(path) do
    case resolve_backend(opts) do
      {:ok, {_name, module}} -> module.transcribe(path, opts)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Opens a live transcription stream and returns the session process.

  Resolves the active backend, then dispatches on its DECLARED capability — not
  on a runtime attempt: `streaming?: true` gets `backend.open_stream/2`,
  `streaming?: false` gets the `FermixCore.Transcription.ChunkedStream` adapter
  wrapping `backend.transcribe/2`. `opts[:backend]` is the same DI seam as
  `transcribe/2`; every other opt is forwarded to the session unchanged, so a
  caller's `:session_id` correlation rides each provider span.

  The backend's `configured?/1` preflight runs BEFORE any process starts: an
  unconfigured backend is a synchronous `{:error, reason}` here rather than a
  session that dies a moment after being handed out. The session's message
  contract is `FermixCore.Transcription.StreamSession`.
  """
  @spec open_stream(pid(), keyword()) :: {:ok, pid()} | {:error, term()}
  def open_stream(consumer, opts \\ []) when is_pid(consumer) and is_list(opts) do
    with {:ok, {_name, module}} <- resolve_backend(opts),
         :ok <- module.configured?(opts) do
      start_session(module, consumer, opts)
    end
  end

  @doc """
  The active backend, once it is known that a live stream on it could be
  opened: it can go live, and its key is set. Opens nothing, so a caller can
  answer before the vendor does. `opts[:backend]` is the seam of `transcribe/2`.
  """
  @spec live_backend(keyword()) :: {:ok, active()} | {:error, not_live_ready()}
  def live_backend(opts \\ []) when is_list(opts) do
    case resolve_backend(opts) do
      {:ok, {name, module}} -> live_ready(name, module, opts)
      {:error, _unknown} -> {:error, :no_backend}
    end
  end

  @doc """
  Every backend a live stream could be opened on as this home is set up, in the
  order Voice settings lists them. It is what a person may be offered when the
  one they chose cannot; nothing here chooses for them.
  """
  @spec live_ready_backends() :: [active()]
  def live_ready_backends do
    Enum.filter(Registry.backends(), fn {name, module} ->
      match?({:ok, _ready}, live_ready(name, module, []))
    end)
  end

  @doc """
  Opens a stream that also sends words while they are being spoken, on the
  backend `live_backend/1` names, and returns the session process.

  It is a path of its own beside `open_stream/2`: a backend declares `live?`
  or it is refused, and there is no chunked adapter behind it, so voice notes
  and meetings keep the models and the behaviour they have. How a consumer
  makes one text of what arrives is in
  `FermixCore.Transcription.StreamSession`, under a live stream.

  Somebody is dictating what nobody else has seen, so every live stream is the
  `live_dictation` agent's, whose content no log or trace keeps.
  """
  @spec open_live(pid(), keyword()) :: {:ok, pid()} | {:error, not_live_ready() | term()}
  def open_live(consumer, opts \\ []) when is_pid(consumer) and is_list(opts) do
    with {:ok, {_name, module}} <- live_backend(opts),
         do: module.open_live(consumer, Keyword.put(opts, :agent, "live_dictation"))
  end

  @doc """
  Resolves the configured active backend as `{name_atom, module}`, or a loud error
  when the `backend` setting is unknown/missing. Exposed for the ingress
  provenance record and (later) `fermix doctor`.
  """
  @spec active_backend() :: {:ok, active()} | {:error, String.t()}
  def active_backend do
    :fermix_core
    |> Application.get_env(:transcription, [])
    |> Registry.active_backend()
  end

  defp start_session(module, consumer, opts) do
    case module.capabilities() do
      %{streaming?: true} -> module.open_stream(consumer, opts)
      %{streaming?: false} -> ChunkedStream.open(consumer, module, opts)
    end
  end

  # Whether it can go live comes first: a backend that never will is not put
  # right by setting it up.
  defp live_ready(name, module, opts) do
    case {module.capabilities(), module.configured?(opts)} do
      {%{live?: false}, _configured} -> {:error, {:not_live, name}}
      {%{live?: true}, :ok} -> {:ok, {name, module}}
      {%{live?: true}, {:error, _reason}} -> {:error, {:not_configured, name}}
    end
  end

  defp resolve_backend(opts) do
    case Keyword.get(opts, :backend) do
      nil -> active_backend()
      module when is_atom(module) -> {:ok, {module.name(), module}}
    end
  end
end
