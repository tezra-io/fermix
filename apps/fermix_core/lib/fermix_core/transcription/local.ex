defmodule FermixCore.Transcription.Local do
  @moduledoc """
  On-device transcription backend: the `fermix-stt` sidecar running Telegram's
  TinyASR over one language pack on this computer. Sound never leaves the
  computer the engine runs on, and there is no key to configure — what it needs
  instead is an installed sidecar and the installed pack of the Speech language.

  TinyASR hears exactly one language and never guesses one: every recognition
  is in `[fermix_core.transcription] speech_language` (`language/1`), with the
  pack that has it (`FermixCore.Transcription.Local.Packs`). Speech in another
  language comes out as wrong words, which is why Settings says so.

  `configured?/1` reports which half is missing as its own error
  (`:sidecar_not_installed` / `:pack_not_installed`) so doctor and the panes can
  each say the one thing that fixes it, and every call fails loud with the same
  reason rather than degrading to a hosted backend. A machine this build pins no
  sidecar for answers `:no_release_pinned` instead, because no install fixes it;
  `available?/1` is the same question asked before anything is chosen, so every
  surface offering the backend can say so up front.

  Installing is a deliberate act: `ensure_installed/1` is called by the install
  job (`capabilities.install.start`, target `local_stt`) and the setup page, and
  by nothing else. Choosing `local` in `config.toml` by hand installs nothing —
  it makes every call fail with the missing half named. Boot never downloads.

  A recording spawns a one-shot sidecar (spawn → hello → recording → shutdown),
  so nothing warm is held between voice notes; a stream owns one sidecar for its
  lifetime, paying the pack load once. A live stream (`open_live/2`) can wait
  (`waits?`): the sidecar is started with its pack loaded before anybody speaks,
  and answers a ping while it waits.
  """

  @behaviour FermixCore.Transcription.Backend

  alias FermixCore.Transcription.Local.Packs
  alias FermixCore.Transcription.Local.Sidecar
  alias FermixCore.Transcription.Local.SidecarInstaller
  alias FermixCore.Transcription.Local.StreamSession
  alias FermixCore.Transcription.StreamSession, as: Contract
  alias FermixCore.Transcription.Support

  @provider :local

  @typedoc "Why the backend cannot run now."
  @type unready ::
          :no_release_pinned
          | :sidecar_not_installed
          | :pack_not_installed
          | {:unknown_language, String.t()}

  @typedoc "How an install is going: bytes downloaded of all it downloads."
  @type progress :: {:bytes, non_neg_integer(), pos_integer()}

  @impl true
  @spec name() :: atom()
  def name, do: @provider

  @impl true
  @spec capabilities() :: FermixCore.Transcription.Backend.capabilities()
  def capabilities, do: %{streaming?: true, local?: true, live?: true, waits?: true}

  @impl true
  @spec configured?(keyword()) :: :ok | {:error, unready()}
  def configured?(opts) when is_list(opts) do
    case ready(opts) do
      {:ok, _where} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The Speech language: `opts[:language]`, or the setting, or English for a home
  that never chose one.
  """
  @spec language(keyword()) :: String.t()
  def language(opts \\ []) when is_list(opts) do
    Keyword.get_lazy(opts, :language, fn ->
      :fermix_core
      |> Application.get_env(:transcription, [])
      |> Keyword.get(:speech_language, Packs.default_language())
    end)
  end

  @doc """
  Whether this machine can run the backend at all: a sidecar is already here
  (installed, or a `dev_local` build), or this build pins one for the machine.
  Asked by every surface that offers the backend, before anything downloads.

  `opts[:releases]` is the pin-table test seam `SidecarInstaller.install/1` takes.
  """
  @spec available?(keyword()) :: boolean()
  def available?(opts \\ []) when is_list(opts) do
    SidecarInstaller.installed?() or SidecarInstaller.release_pinned?(opts)
  end

  @doc """
  What a surface does with the on-device choice, given the backend in force.

  `:offer` lists it as a choice wherever this machine can run it.
  `{:shown, sentence}` lists it disabled, with the sentence saying why, where a
  configuration already names it on a machine with no build. `{:hidden,
  sentence}` leaves it out, and the sentence is what a door answers a request
  that asks for it anyway.
  """
  @spec offer(String.t(), keyword()) :: :offer | {:shown, String.t()} | {:hidden, String.t()}
  def offer(in_force, opts \\ []) when is_binary(in_force) and is_list(opts) do
    sentence = SidecarInstaller.error_message(:no_release_pinned)

    cond do
      available?(opts) -> :offer
      in_force == Atom.to_string(@provider) -> {:shown, sentence}
      true -> {:hidden, sentence}
    end
  end

  @impl true
  @spec transcribe(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def transcribe(path, opts \\ []) when is_binary(path) and is_list(opts) do
    model = model(opts)

    case ready(opts) do
      {:ok, where} ->
        Support.with_provider_call(@provider, model, opts, fn ->
          Sidecar.batch(path, Keyword.merge(opts, where))
        end)

      {:error, reason} ->
        Support.provider_call_error(@provider, model, opts, reason)
    end
  end

  @impl true
  @spec open_stream(pid(), keyword()) :: {:ok, pid()} | {:error, term()}
  def open_stream(consumer, opts) when is_pid(consumer) and is_list(opts),
    do: open(consumer, Keyword.put(opts, :live?, false))

  @impl true
  @spec open_live(pid(), keyword()) :: {:ok, pid()} | {:error, term()}
  def open_live(consumer, opts) when is_pid(consumer) and is_list(opts),
    do: open(consumer, Keyword.put(opts, :live?, true))

  @doc """
  What a live stream would be opened with now, as a digest: the sidecar, the
  pack and the language. A stream opened early is fit for a dictation only
  while all three are the same.
  """
  @impl true
  @spec live_settings(keyword()) :: {:ok, binary()} | {:error, term()}
  def live_settings(opts) when is_list(opts) do
    with {:ok, where} <- ready(opts),
         {:ok, binary} <- SidecarInstaller.binary_path() do
      {:ok, :crypto.hash(:sha256, [binary, 0, where[:pack], 0, where[:language]])}
    end
  end

  @doc """
  Installs the sidecar and the Speech language's pack, then removes every other
  pack: the one function the install job and the setup page call. Idempotent:
  both halves short-circuit when already present.

  `opts[:progress]` is an arity-1 function given `t:progress/0` — the whole
  before the first byte, then at most once a percent — so a surface can fill a
  ring; `opts[:language]` installs another language than the setting's, and
  `opts[:releases]`, `opts[:catalog]` and `opts[:req_options]` are the test
  seams of the two installers.
  """
  @spec ensure_installed(keyword()) :: :ok | {:error, term()}
  def ensure_installed(opts \\ []) when is_list(opts) do
    with {:ok, pack} <- Packs.pack(language(opts)) do
      total = SidecarInstaller.download_bytes(opts) + pack_bytes(pack, opts)
      opts = Keyword.put(opts, :progress, counter(Keyword.get(opts, :progress), total))

      with {:ok, _path} <- install_sidecar(opts),
           :ok <- Packs.install(pack, opts) do
        Packs.prune(pack)
      end
    end
  end

  @doc """
  Whether speech on this computer runs here: the sidecar starts, locks itself,
  loads the Speech language's pack and opens a stream, which is let go at once
  with nothing sent, so it costs no provider call. The install job asks this
  before it sets dictation to on-device speech.
  """
  @spec starts(keyword()) :: :ok | {:error, term()}
  def starts(opts \\ []) when is_list(opts) do
    case open(self(), Keyword.merge(opts, live?: true, wait?: true)) do
      {:ok, session} -> Contract.release(session)
      {:error, reason} -> {:error, reason}
    end
  end

  defp open(consumer, opts) do
    case ready(opts) do
      {:ok, where} -> StreamSession.open(consumer, Keyword.merge(opts, where))
      {:error, reason} -> {:error, reason}
    end
  end

  # Where a recognition runs: the installed pack of the Speech language.
  defp ready(opts) do
    language = language(opts)

    with :ok <- sidecar_present(opts),
         {:ok, pack} <- Packs.pack(language),
         :ok <- pack_present(pack) do
      {:ok, [pack: Packs.dir(pack), language: language]}
    end
  end

  defp pack_present(pack),
    do: if(Packs.installed?(pack), do: :ok, else: {:error, :pack_not_installed})

  defp model(opts) do
    case Packs.pack(language(opts)) do
      {:ok, pack} -> StreamSession.model(Packs.dir(pack))
      {:error, _unknown} -> "tinyasr"
    end
  end

  defp pack_bytes(pack, opts) do
    if Packs.installed?(pack), do: 0, else: Packs.download_bytes(pack, opts)
  end

  defp install_sidecar(opts) do
    case SidecarInstaller.installed?() do
      true -> SidecarInstaller.binary_path()
      false -> SidecarInstaller.install(opts)
    end
  end

  # Both installers tell each piece they download; the surface is told the sum,
  # once a percent. The cell is this install's own, and every piece arrives in
  # the caller's process.
  defp counter(nil, _total), do: fn _bytes -> :ok end
  defp counter(_report, 0), do: fn _bytes -> :ok end

  defp counter(report, total) when is_function(report, 1) do
    cell = :atomics.new(2, [])
    report.({:bytes, 0, total})

    fn bytes ->
      done = min(:atomics.add_get(cell, 1, bytes), total)
      percent = div(done * 100, total)

      if percent > :atomics.get(cell, 2) do
        :atomics.put(cell, 2, percent)
        report.({:bytes, done, total})
      end
    end
  end

  # An absent sidecar is one of two answers: installable here, or not built for
  # this machine at all. Only the first is fixed by an install.
  defp sidecar_present(opts) do
    cond do
      SidecarInstaller.installed?() -> :ok
      SidecarInstaller.release_pinned?(opts) -> {:error, :sidecar_not_installed}
      true -> {:error, :no_release_pinned}
    end
  end
end
