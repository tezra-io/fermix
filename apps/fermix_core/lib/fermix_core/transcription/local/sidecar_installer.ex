defmodule FermixCore.Transcription.Local.SidecarInstaller do
  @moduledoc """
  Installs and locates the `fermix-stt` sidecar binary under
  `FERMIX_HOME/plugins/stt/<version>/<target>/fermix-stt`.

  **fermix pins the checksums.** Unlike the compux sidecar — whose Elixir
  library half carries its own `checksum-compux.exs` — fermix-stt is a plain
  Rust artifact with no library to own the pin, so the release choreography ends
  in a PR against `@releases` here. A target with no pin has no build this fermix
  can install: `install/1` refuses loud rather than downloading something
  unpinned, and `release_pinned?/1` answers the same question for every surface
  deciding whether to offer on-device speech at all.

  The install path carries the version this build speaks to, so moving the pin
  installs the new sidecar beside the old one, and the install removes every
  other version once the new one is in place: an old sidecar fails every call
  on the protocol check and would only keep its bytes. The sidecar is
  device-local, like everything under `plugins/`.

  Resolution prefers a `dev_local` build (the sidecar-author loop) so a locally
  built binary can be driven without a release, on any target: set
  `[fermix_core.plugins] dev_local` to a checkout holding
  `stt_sidecar/bin/<target>/fermix-stt`. That loop is for sidecar authors, so it
  is documented here and never in operator copy. `binary_path/0` and
  `installed?/0` never download — they run on the readiness and spawn hot paths.
  `install/1` is called only from the install job, never from a session or
  from boot.
  """

  import Bitwise, only: [&&&: 2]

  alias FermixCore.Net.StreamDownload
  alias FermixCore.Setup.ConfigStore

  @command "fermix-stt"
  @plugin_name "stt_sidecar"
  @version "0.2.0"

  # target => %{url:, sha256:, bytes:}, each taken from the release's own
  # SHA256SUMS and checked against the downloaded binary; `bytes` lets the
  # install job's progress know its whole before the first byte. The release
  # builds no macos-x86_64 (GitHub retired its Intel macOS runners), and a
  # target with no pin refuses via `@no_release_pinned_message`.
  @releases %{
    "macos-aarch64" => %{
      url:
        "https://github.com/tezra-io/fermix-stt/releases/download/v0.2.0/fermix-stt-macos-aarch64",
      sha256: "d82c7c92ef0023fead90799795cb6d1b4b0a9cc59bbcb730006460aef501259c",
      bytes: 2_043_504
    },
    "linux-x86_64" => %{
      url:
        "https://github.com/tezra-io/fermix-stt/releases/download/v0.2.0/fermix-stt-linux-x86_64",
      sha256: "ee1863472e367b371a8af2d534889b86bcfb9807be9849509364d3312fa730f3",
      bytes: 2_762_664
    },
    "linux-aarch64" => %{
      url:
        "https://github.com/tezra-io/fermix-stt/releases/download/v0.2.0/fermix-stt-linux-aarch64",
      sha256: "af957c088380634716914651e3e20a0908aad8d1ff11bfdfb90ee55a76d113ad",
      bytes: 2_236_488
    }
  }

  # What an operator on a machine with no pinned build can act on: nothing to
  # install, one other choice to make.
  @no_release_pinned_message "On-device speech isn't available on this machine. " <>
                               "Choose another transcription backend."

  @typedoc "A pinned artifact for one host target."
  @type release :: %{url: String.t(), sha256: String.t(), bytes: pos_integer()}

  @doc "The stable identifier the setup card keys off."
  @spec plugin_name() :: String.t()
  def plugin_name, do: @plugin_name

  @doc "The sidecar version this build installs and speaks to."
  @spec version() :: String.t()
  def version, do: @version

  @doc "The pin table, target => url, sha256 and bytes (a release fact, never edited by hand)."
  @spec releases() :: %{String.t() => release()}
  def releases, do: @releases

  @doc """
  Operator-facing copy for a machine this build has no sidecar for, rendered
  verbatim wherever on-device speech is refused: doctor, both setup doors, the
  install job and the disabled choice.
  """
  @spec error_message(:no_release_pinned) :: String.t()
  def error_message(:no_release_pinned), do: @no_release_pinned_message

  @doc """
  Whether this build pins a release artifact for the host target, so "not
  installed" and "not installable here" stay different answers.

  `releases:` is the same test seam `install/1` takes.
  """
  @spec release_pinned?(keyword()) :: boolean()
  def release_pinned?(opts \\ []) when is_list(opts) do
    releases = Keyword.get(opts, :releases, @releases)

    case target() do
      {:ok, target} -> Map.has_key?(releases, target)
      {:error, _reason} -> false
    end
  end

  @doc "The release-artifact target string for this host."
  @spec target() :: {:ok, String.t()} | {:error, {:unsupported_target, String.t()}}
  def target do
    with {:ok, os} <- host_os(),
         {:ok, arch} <- host_arch() do
      {:ok, os <> "-" <> arch}
    end
  end

  @doc """
  Resolves the sidecar path **without downloading** — a `dev_local` build first,
  else the installed binary for this host.
  """
  @spec binary_path() :: {:ok, Path.t()} | {:error, :not_installed}
  def binary_path do
    case dev_local_build() do
      path when is_binary(path) -> {:ok, path}
      nil -> installed_path()
    end
  end

  @doc "True when the sidecar is present and executable, without downloading."
  @spec installed?() :: boolean()
  def installed? do
    case binary_path() do
      {:ok, path} -> File.regular?(path) and executable?(path)
      {:error, :not_installed} -> false
    end
  end

  @doc """
  How many bytes `install/1` would download: none once the sidecar is here, the
  pinned size of this host's release otherwise, and none where nothing is
  pinned (the install then refuses). `releases:` is the seam `install/1` takes.
  """
  @spec download_bytes(keyword()) :: non_neg_integer()
  def download_bytes(opts \\ []) when is_list(opts) do
    with false <- installed?(),
         {:ok, target} <- target(),
         {:ok, release} <- pinned_release(Keyword.get(opts, :releases, @releases), target) do
      release.bytes
    else
      _here_or_unpinned -> 0
    end
  end

  @doc """
  Downloads the pinned sidecar for this host, verifies its sha256, installs it
  executable and atomically, then removes every other version.

  `opts`: `progress:`, an arity-1 function given the bytes of each piece
  downloaded; and the test seams `releases:` and `req_options:` (passed through
  to `StreamDownload`). The shipped call uses the baked pins.
  """
  @spec install(keyword()) ::
          {:ok, Path.t()}
          | {:error, :no_release_pinned | {:unsupported_target, String.t()} | term()}
  def install(opts \\ []) when is_list(opts) do
    releases = Keyword.get(opts, :releases, @releases)

    with {:ok, target} <- target(),
         {:ok, release} <- pinned_release(releases, target),
         {:ok, path} <- download(target, release, opts),
         :ok <- remove_other_versions() do
      {:ok, path}
    end
  end

  defp pinned_release(releases, target) do
    case Map.get(releases, target) do
      %{url: url, sha256: sha256, bytes: bytes}
      when is_binary(url) and is_binary(sha256) and is_integer(bytes) ->
        {:ok, %{url: url, sha256: sha256, bytes: bytes}}

      _absent ->
        {:error, :no_release_pinned}
    end
  end

  defp download(target, release, opts) do
    dest = install_path(target)
    partial = dest <> ".partial"
    progress = Keyword.get(opts, :progress, fn _bytes -> :ok end)
    req_options = Keyword.get(opts, :req_options, [])
    File.mkdir_p!(Path.dirname(dest))

    with :ok <- StreamDownload.download(release.url, partial, req_options, progress),
         :ok <- verify(partial, release.sha256),
         :ok <- File.rename(partial, dest),
         :ok <- File.chmod(dest, 0o755) do
      {:ok, dest}
    else
      {:error, reason} ->
        discard(partial)
        {:error, reason}
    end
  end

  # The unversioned `bin/` of v0.1.1 and every other version: each would only
  # fail the protocol check.
  defp remove_other_versions do
    stt_root()
    |> Path.join("*")
    |> Path.wildcard()
    |> Enum.reject(&(Path.basename(&1) == @version))
    |> Enum.reduce_while(:ok, fn path, :ok ->
      case File.rm_rf(path) do
        {:ok, _removed} -> {:cont, :ok}
        {:error, reason, file} -> {:halt, {:error, {:remove_failed, file, reason}}}
      end
    end)
  end

  defp verify(path, sha256) do
    case StreamDownload.check_sha256(path, sha256) do
      :ok ->
        :ok

      {:error, {:sha256_mismatch, expected: expected, actual: actual}} ->
        {:error, {:checksum_mismatch, expected, actual}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A partial download is worthless and must never be mistaken for an install;
  # a missing file here is the same outcome, so only the removal matters.
  defp discard(path) do
    _ = File.rm(path)
    :ok
  end

  defp install_path(target), do: Path.join([stt_root(), @version, target, @command])

  defp installed_path do
    with {:ok, target} <- target(),
         path = install_path(target),
         true <- File.regular?(path) do
      {:ok, path}
    else
      _absent -> {:error, :not_installed}
    end
  end

  # `<[fermix_core.plugins] dev_local>/stt_sidecar/bin/<target>/fermix-stt`.
  defp dev_local_build do
    with root when is_binary(root) and root != "" <- dev_local_root(),
         {:ok, target} <- target() do
      candidate = Path.join([root, @plugin_name, "bin", target, @command])
      if File.regular?(candidate), do: candidate, else: nil
    else
      _other -> nil
    end
  end

  defp dev_local_root do
    :fermix_core |> Application.get_env(:plugins, []) |> Keyword.get(:dev_local)
  end

  defp stt_root, do: Path.join(ConfigStore.workspace_paths().plugins, "stt")

  defp host_os do
    case :os.type() do
      {:unix, :darwin} -> {:ok, "macos"}
      {:unix, :linux} -> {:ok, "linux"}
      other -> {:error, {:unsupported_target, inspect(other)}}
    end
  end

  defp host_arch do
    case :erlang.system_info(:system_architecture) |> List.to_string() do
      "aarch64" <> _rest -> {:ok, "aarch64"}
      "arm64" <> _rest -> {:ok, "aarch64"}
      "x86_64" <> _rest -> {:ok, "x86_64"}
      "amd64" <> _rest -> {:ok, "x86_64"}
      other -> {:error, {:unsupported_target, other}}
    end
  end

  defp executable?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{mode: mode}} -> (mode &&& 0o111) != 0
      {:error, _reason} -> false
    end
  end
end
