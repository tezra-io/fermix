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
  Why there is no live stream to open: dictation's backend has no key, or cannot
  go live, each naming it; or no backend is chosen that Fermix knows.
  """
  @type not_live_ready ::
          {:not_configured | :not_installed | :no_build | :not_live, atom()} | :no_backend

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
  Transcribes `path`, a dictation somebody recorded whole, through dictation's
  backend (`Registry.dictation_backend/1`), which here need not go live. A
  backend other than voice notes' writes with its own default model, as in
  `open_live/2`. `opts` are those of `transcribe/2`.
  """
  @spec transcribe_dictation(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def transcribe_dictation(path, opts \\ []) when is_binary(path) and is_list(opts) do
    with {:ok, {name, module}} <- resolve_backend(opts, &Registry.dictation_backend/1) do
      module.transcribe(path, own_model(opts, name))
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
  Dictation's backend (`Registry.dictation_backend/1`), once it is known that a
  live stream on it could be opened: it can go live, and its key is set. Opens
  nothing, so a caller can answer before the vendor does. `opts[:backend]` is
  the seam of `transcribe/2`.

  An on-device backend has no key: it is `:not_installed` while an install
  would fix it, and `:no_build` on a machine this build has none for.
  """
  @spec live_backend(keyword()) :: {:ok, active()} | {:error, not_live_ready()}
  def live_backend(opts \\ []) when is_list(opts) do
    case resolve_backend(opts, &Registry.dictation_backend/1) do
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

  The shared `model` key belongs to voice notes' backend, and a model of one
  provider is refused by another, so a stream on any other backend takes that
  one's default.

  Somebody is dictating what nobody else has seen, so every live stream is the
  `live_dictation` agent's, whose content no log or trace keeps.
  """
  @spec open_live(pid(), keyword()) :: {:ok, pid()} | {:error, not_live_ready() | term()}
  def open_live(consumer, opts \\ []) when is_pid(consumer) and is_list(opts) do
    with {:ok, {name, module}} <- live_backend(opts) do
      opts = opts |> Keyword.put(:agent, "live_dictation") |> own_model(name)
      module.open_live(consumer, opts)
    end
  end

  @doc """
  What a live stream on `module` would be opened with now, as something to
  compare: the same means the same provider, address and key, none of which it
  shows. `:none` when `module` does not declare `waits?`, or has no key, so there
  is nothing to open ahead of time. `opts` are those of `open_live/2`, which
  opens a stream that waits when they hold `wait?: true`.
  """
  @spec live_settings(module(), keyword()) :: {:ok, {module(), binary()}} | :none
  def live_settings(module, opts) when is_atom(module) and is_list(opts) do
    with %{waits?: true} <- module.capabilities(),
         {:ok, digest} <- module.live_settings(opts) do
      {:ok, {module, digest}}
    else
      _cannot_wait_or_no_key -> :none
    end
  end

  @doc """
  Resolves the configured active backend as `{name_atom, module}`, or a loud error
  when the `backend` setting is unknown/missing. Exposed for the ingress
  provenance record and (later) `fermix doctor`.
  """
  @spec active_backend() :: {:ok, active()} | {:error, String.t()}
  def active_backend, do: Registry.active_backend(config())

  @doc "Dictation's backend, whether or not it can go live. See `active_backend/0`."
  @spec dictation_backend() :: {:ok, active()} | {:error, String.t()}
  def dictation_backend, do: Registry.dictation_backend(config())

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
      {%{live?: true}, {:error, reason}} -> {:error, {unready(reason), name}}
    end
  end

  defp unready(reason) when reason in [:sidecar_not_installed, :pack_not_installed],
    do: :not_installed

  defp unready(:no_release_pinned), do: :no_build
  defp unready(_reason), do: :not_configured

  defp own_model(opts, name) do
    with false <- match?({:ok, {^name, _module}}, active_backend()),
         {:ok, model} <- Registry.default_model(name) do
      Keyword.put_new(opts, :model, model)
    else
      _voice_notes_or_modelless -> opts
    end
  end

  defp resolve_backend(opts, chosen \\ &Registry.active_backend/1) do
    case Keyword.get(opts, :backend) do
      nil -> chosen.(config())
      module when is_atom(module) -> {:ok, {module.name(), module}}
    end
  end

  defp config, do: Application.get_env(:fermix_core, :transcription, [])
end
