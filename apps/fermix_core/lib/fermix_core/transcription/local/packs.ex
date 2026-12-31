defmodule FermixCore.Transcription.Local.Packs do
  @moduledoc """
  The language packs the `fermix-stt` sidecar recognizes with: Telegram's
  TinyASR models, each covering a group of languages, and the Silero voice
  detector they all run with.

  A pack folder holds exactly the two files the sidecar reads, unzipped:
  `model.tzf` and `silero_vad.onnx`. One lives on disk at a time, under
  `FERMIX_HOME/models/stt/tinyasr/<revision>/<pack>/`, the pack of the Speech
  language. That tree is created at install time — deliberately not a
  `ConfigStore` workspace directory, so a fresh home never grows a model tree it
  may never use. It is device-local: a home moved to another computer installs
  its pack there.

  ## Pins

  Everything comes from one revision of Telegram's Hugging Face repository
  (`TelegramMessenger/TinyASR`, Apache-2.0), and each file is pinned by the
  sha256 and size of its gzip as published there. A file is downloaded to a
  staging folder beside the packs, checked, unzipped there, and only then is
  the whole folder renamed into place, so a partial or altered pack is never
  mistaken for an installed one. `installed?/1` checks presence only: the bytes
  were proven at install. A new revision is a new pin of every file, after its
  license is read again.

  ## Languages

  TinyASR hears exactly one language and never guesses one, so a recognition
  names it: the code the pack itself uses (`"en"`, `"uz-Cyrl"`, ...). English
  is in more than one pack; it is the `en-ru-uk` pack's, whose numbers
  Telegram publishes for it.
  """

  alias FermixCore.Net.StreamDownload
  alias FermixCore.Setup.ConfigStore

  @revision "0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239"
  @source "https://huggingface.co/TelegramMessenger/TinyASR/resolve/#{@revision}/models/"
  @engine "tinyasr"
  @default_language "en"
  @model_file "model.tzf"
  @vad_file "silero_vad.onnx"
  @vad_gzip "silero_vad.onnx.gz"
  @chunk_bytes 65_536

  # The repository's file => {sha256, bytes} of that gzip at @revision, as its
  # tree API reports them (the LFS object id is the file's sha256), checked
  # against a download of the English pack and the detector.
  @files %{
    "am.tzf.gz" =>
      {"51a75b6df8bdc1b1d220015c5a9849499dfe63b8e1c59b7e9d4fa5777f6bb827", 36_730_123},
    "ar.tzf.gz" =>
      {"ab77dcb6a17fd2b4b0d0ecf1534f6b1147ab28dbabcd6e5a4c4340bdd5eeb4e3", 31_288_180},
    "be.tzf.gz" =>
      {"550c75a2e67f7d9a8f9a294a30d174ea3d4e6823035ce7905581f034c406f744", 36_771_925},
    "bg-sr-hr-bs-sl-mk.tzf.gz" =>
      {"5a0818f88129b4ca15a6e5684901329a056661d9b8b8025d69ac8bb242d9d189", 36_792_910},
    "bn.tzf.gz" =>
      {"acf676cdf33b97072f83224a5af7af105f1a4d86d7e448b6a4afc5d387cba791", 35_834_382},
    "el.tzf.gz" =>
      {"d3f8672c1908d2bcc34c92ee33b32ea89deea0c0e94559b923d5b4a7f3cc2361", 35_845_004},
    "en-es-it-pt.tzf.gz" =>
      {"7f2dcfcf16abd076769291aff538afa48ae08697c1ec69b90c7b9896f28b2e20", 32_201_841},
    "en-fa.tzf.gz" =>
      {"026ec5da9f9eede7619f2c18e1fe2766a389dd6368f998572d2edc7cb9e36411", 30_111_631},
    "en-km.tzf.gz" =>
      {"3c967ecf85208ef859f8610084df306b844f01a82f072aeda1413f960774d590", 30_127_841},
    "en-ru-uk.tzf.gz" =>
      {"5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53", 33_400_935},
    "fa.tzf.gz" =>
      {"88dce8f9af55e337f325834222808017fe5764a35e5a8ac52375b4779808e71f", 35_815_690},
    "fr-de.tzf.gz" =>
      {"bad824503ae2250abab9004e36e863746e540209e01200a2294314e185a6b226", 32_274_593},
    "gu-bn-pa-si-or-as.tzf.gz" =>
      {"5199fb8981ed019731d7baa1b078043607814b9c10ee76f0ef741a4583d9c83d", 38_290_793},
    "he.tzf.gz" =>
      {"dcda824d137c690816796803af6dfccaab82beb3a1d9387e446803b12aa2d365", 37_799_563},
    "hi-mr-ur.tzf.gz" =>
      {"e3e961db0dfb0fc7508b70015280a1e7aae97d5a458840ca08b7d475e59a94ed", 31_845_582},
    "hu-fi-et.tzf.gz" =>
      {"1a9748a89206e1dd0d34111d36e9c26e6ce81118da9258287601adcaaebca353", 37_774_766},
    "id-ms.tzf.gz" =>
      {"5f4dc3a9a59b4ffbac3dfcef3cbd487c1859cb3967f38c1400e7a85230ae7eac", 31_307_736},
    "ja.tzf.gz" =>
      {"a45ae9ceefd835f445129186d305162ee40a2c7603b2c8bd762e4a51cbb303d7", 38_764_152},
    "ka-hy.tzf.gz" =>
      {"28977ea8f4dae34968e1bc8f717dc8c34773fdbad97e5991c4fa369e22e5d73b", 36_813_389},
    "kk-ky.tzf.gz" =>
      {"9af0bc3bb49824d7c5e02a9f81118b19d5d8984af75479a8ab18e8e0ccc7bd12", 37_766_858},
    "ko.tzf.gz" =>
      {"90628502ceb88b0d06f7d47a0d01f2a2c5be7ff5df940050c8a58837396a24f0", 37_771_646},
    "ku.tzf.gz" =>
      {"142e1985f19571e75761fecd7d40d27d67f6c21090e4245cdebbb28205b08ae8", 36_787_158},
    "lt-lv.tzf.gz" =>
      {"908d833e27a77289c20ff114b9567e45836d33eb7b79af037df649906b7d6991", 36_807_639},
    "mn.tzf.gz" =>
      {"4ad0c074a4996f2e7de27a96504b5967fb53dc218b1c701c7c7b34d87f50f295", 36_715_471},
    "my.tzf.gz" =>
      {"d0deec7b8c745e5f66424c3b98e745d300b0c5f881372a040216dfcbdffda7ce", 35_838_550},
    "nl-sv-no-da-is-af.tzf.gz" =>
      {"f3953e13b986071c11fc333ae6d9ca973fc0a67e9364fb5203e4ac7082e8d234", 38_278_216},
    "pl-cs-sk.tzf.gz" =>
      {"66ecf9a7b787e9dc77e8b1eb56357e38f309101ea8c531825b34961f8da891fd", 31_813_763},
    "ro-sq.tzf.gz" =>
      {"3ded1e7a2330cf38ebabbf1521d90f91ab6f3c32fbf01be009910fc190546d91", 36_809_390},
    "ta-te-kn-ml.tzf.gz" =>
      {"650a602c38c3472f0edc7aed79419fa059dc1b8887dc2e49e2333503add04853", 38_749_394},
    "tg.tzf.gz" =>
      {"362f72d70df36b7c7dfeb78b440165d2c3035468dcb39eed0997aa371ebe2f69", 36_742_394},
    "th-lo.tzf.gz" =>
      {"0293cfe94a3a344c308365e348570427d6436f7bcc737da961d69eedc4c2b7d8", 36_804_870},
    "tk.tzf.gz" =>
      {"17c8a03f92f6a80f3d20536fea81b685b8fe801f7b2226c767cf0f27fb27c967", 36_778_359},
    "tr-az.tzf.gz" =>
      {"8c24de3262e4615cb0734a32be7ebf9e48eaddf60d9a9bfd4f95d16bb0691a78", 31_313_496},
    "tt-ba.tzf.gz" =>
      {"3417ec872ce7cd9fff0935534a01d788d05b66d5c3e1b6c84f2b46d020442052", 37_754_681},
    "uz.tzf.gz" =>
      {"28593eb4d94907077162a508c3953913e25ee1ae7e1c49888812e86e4a955546", 34_192_838},
    "vi.tzf.gz" =>
      {"57435cb0ccc03aabd571b15fe550dcb5474f7abc75d4e7f541aaa7d5cf6d25fe", 36_794_068},
    "yue.tzf.gz" =>
      {"8e7cce5aed5c546930259bb7f0eb5073b72194c2a403775b5b30e00c32fec29e", 39_728_127},
    "zh.tzf.gz" =>
      {"533cd1ccf30fc6f4e0308dfa81f80f0323bacc51a927c1850a24e7a8e176bb59", 37_248_428},
    @vad_gzip => {"4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13", 1_936_861}
  }

  # Every language and script TinyASR's README lists at this revision: its code
  # as the pack names it, the name Settings shows, and the pack, by that name.
  @languages [
    {"af", "Afrikaans", "nl-sv-no-da-is-af"},
    {"sq", "Albanian", "ro-sq"},
    {"am", "Amharic", "am"},
    {"ar", "Arabic", "ar"},
    {"hy", "Armenian", "ka-hy"},
    {"as", "Assamese", "gu-bn-pa-si-or-as"},
    {"az", "Azerbaijani", "tr-az"},
    {"ba", "Bashkir", "tt-ba"},
    {"be", "Belarusian", "be"},
    {"bn", "Bengali", "bn"},
    {"bs", "Bosnian", "bg-sr-hr-bs-sl-mk"},
    {"bg", "Bulgarian", "bg-sr-hr-bs-sl-mk"},
    {"my", "Burmese", "my"},
    {"yue", "Cantonese", "yue"},
    {"zh-Hans", "Chinese (Simplified)", "zh"},
    {"zh-Hant", "Chinese (Traditional)", "zh"},
    {"hr", "Croatian", "bg-sr-hr-bs-sl-mk"},
    {"cs", "Czech", "pl-cs-sk"},
    {"da", "Danish", "nl-sv-no-da-is-af"},
    {"nl", "Dutch", "nl-sv-no-da-is-af"},
    {"en", "English", "en-ru-uk"},
    {"et", "Estonian", "hu-fi-et"},
    {"fi", "Finnish", "hu-fi-et"},
    {"fr", "French", "fr-de"},
    {"ka", "Georgian", "ka-hy"},
    {"de", "German", "fr-de"},
    {"el", "Greek", "el"},
    {"gu", "Gujarati", "gu-bn-pa-si-or-as"},
    {"he", "Hebrew", "he"},
    {"hi", "Hindi", "hi-mr-ur"},
    {"hu", "Hungarian", "hu-fi-et"},
    {"is", "Icelandic", "nl-sv-no-da-is-af"},
    {"id", "Indonesian", "id-ms"},
    {"it", "Italian", "en-es-it-pt"},
    {"ja", "Japanese", "ja"},
    {"ja-Hira", "Japanese (Hiragana)", "ja"},
    {"ja-Kana", "Japanese (Katakana)", "ja"},
    {"kn", "Kannada", "ta-te-kn-ml"},
    {"kk", "Kazakh", "kk-ky"},
    {"km", "Khmer", "en-km"},
    {"ko", "Korean", "ko"},
    {"ku-Kurmanji", "Kurdish (Kurmanji)", "ku"},
    {"ku-Sorani", "Kurdish (Sorani)", "ku"},
    {"ky", "Kyrgyz", "kk-ky"},
    {"lo", "Lao", "th-lo"},
    {"lv", "Latvian", "lt-lv"},
    {"lt", "Lithuanian", "lt-lv"},
    {"mk", "Macedonian", "bg-sr-hr-bs-sl-mk"},
    {"ms", "Malay", "id-ms"},
    {"ml", "Malayalam", "ta-te-kn-ml"},
    {"mr", "Marathi", "hi-mr-ur"},
    {"mn", "Mongolian", "mn"},
    {"no-Bokmål", "Norwegian (Bokmål)", "nl-sv-no-da-is-af"},
    {"no-Nynorsk", "Norwegian (Nynorsk)", "nl-sv-no-da-is-af"},
    {"or", "Odia", "gu-bn-pa-si-or-as"},
    {"fa", "Persian", "fa"},
    {"pl", "Polish", "pl-cs-sk"},
    {"pt", "Portuguese", "en-es-it-pt"},
    {"pa", "Punjabi", "gu-bn-pa-si-or-as"},
    {"ro", "Romanian", "ro-sq"},
    {"ru", "Russian", "en-ru-uk"},
    {"sr", "Serbian (Cyrillic)", "bg-sr-hr-bs-sl-mk"},
    {"sr_latn", "Serbian (Latin)", "bg-sr-hr-bs-sl-mk"},
    {"si", "Sinhala", "gu-bn-pa-si-or-as"},
    {"sk", "Slovak", "pl-cs-sk"},
    {"sl", "Slovenian", "bg-sr-hr-bs-sl-mk"},
    {"es", "Spanish", "en-es-it-pt"},
    {"sv", "Swedish", "nl-sv-no-da-is-af"},
    {"tg", "Tajik", "tg"},
    {"ta", "Tamil", "ta-te-kn-ml"},
    {"tt", "Tatar", "tt-ba"},
    {"te", "Telugu", "ta-te-kn-ml"},
    {"th", "Thai", "th-lo"},
    {"tr", "Turkish", "tr-az"},
    {"tk", "Turkmen", "tk"},
    {"uk", "Ukrainian", "en-ru-uk"},
    {"ur", "Urdu", "hi-mr-ur"},
    {"uz-Cyrl", "Uzbek (Cyrillic)", "uz"},
    {"uz-Latn", "Uzbek (Latin)", "uz"},
    {"uz-Latin-Russian", "Uzbek (Mixed scripts)", "uz"},
    {"vi", "Vietnamese", "vi"}
  ]

  @typedoc "A pack's name: `\"en-ru-uk\"`."
  @type pack :: String.t()

  @typedoc """
  The pinned files a test installs from in place of the real ones: each
  repository file name to the sha256 and size of its gzip.
  """
  @type catalog :: %{String.t() => {String.t(), pos_integer()}}

  @doc "The Hugging Face revision every pack is pinned to."
  @spec revision() :: String.t()
  def revision, do: @revision

  @doc "The Speech language of a home that never chose one."
  @spec default_language() :: String.t()
  def default_language, do: @default_language

  @doc "Every language a pack recognizes, as `{code, name}`, by name."
  @spec languages() :: [{String.t(), String.t()}]
  def languages, do: Enum.map(@languages, fn {code, label, _pack} -> {code, label} end)

  @doc "The pack that recognizes `language`."
  @spec pack(String.t()) :: {:ok, pack()} | {:error, {:unknown_language, String.t()}}
  def pack(language) when is_binary(language) do
    case List.keyfind(@languages, language, 0) do
      {^language, _label, pack} -> {:ok, pack}
      nil -> {:error, {:unknown_language, language}}
    end
  end

  @doc "The name Settings shows for `language`."
  @spec label(String.t()) :: {:ok, String.t()} | {:error, {:unknown_language, String.t()}}
  def label(language) when is_binary(language) do
    case List.keyfind(@languages, language, 0) do
      {^language, label, _pack} -> {:ok, label}
      nil -> {:error, {:unknown_language, language}}
    end
  end

  @doc "The root of the model tree: `FERMIX_HOME/models/stt`."
  @spec root() :: Path.t()
  def root, do: Path.join([ConfigStore.fermix_home(), "models", "stt"])

  @doc "The folder an installed `pack` lives in."
  @spec dir(pack()) :: Path.t()
  def dir(pack) when is_binary(pack), do: Path.join([root(), @engine, @revision, pack])

  @doc "Whether `pack` is installed: both its files are there. Never downloads."
  @spec installed?(pack()) :: boolean()
  def installed?(pack) when is_binary(pack) do
    dir = dir(pack)
    File.regular?(Path.join(dir, @model_file)) and File.regular?(Path.join(dir, @vad_file))
  end

  @doc "How many bytes an install of `pack` downloads: its gzip and the detector's."
  @spec download_bytes(pack(), keyword()) :: non_neg_integer()
  def download_bytes(pack, opts \\ []) when is_binary(pack) and is_list(opts) do
    catalog = Keyword.get(opts, :catalog, @files)

    pack
    |> files()
    |> Enum.map(fn {gzip, _name} -> catalog |> Map.fetch!(gzip) |> elem(1) end)
    |> Enum.sum()
  end

  @doc """
  Downloads, checks and unzips `pack`, then moves it into place whole. Already
  installed is `:ok` without a request.

  Called only by `FermixCore.Transcription.Local.ensure_installed/1`, from the
  install job — never at boot. `opts`: `progress:`, an arity-1 function given
  the bytes of each piece downloaded; and the test seams `catalog:` and
  `req_options:`.
  """
  @spec install(pack(), keyword()) :: :ok | {:error, term()}
  def install(pack, opts \\ []) when is_binary(pack) and is_list(opts) do
    catalog = Keyword.get(opts, :catalog, @files)

    cond do
      not Map.has_key?(catalog, pack <> ".tzf.gz") -> {:error, {:unknown_pack, pack}}
      installed?(pack) -> :ok
      true -> stage(pack, catalog, opts)
    end
  end

  @doc """
  Removes every pack but `pack`, every other revision, the speech model of the
  build before TinyASR (Parakeet, under `sherpa-onnx`), and the staging folders
  an earlier run of the engine stopped in the middle of. An install still
  running in this one (the setup page's beside the app's) keeps its own. Called
  once `pack` is installed and in use.
  """
  @spec prune(pack()) :: :ok | {:error, term()}
  def prune(pack) when is_binary(pack) do
    keep = dir(pack)
    stale = [Path.join(root(), "sherpa-onnx") | other_folders(keep)] ++ earlier_staging()

    Enum.reduce_while(stale, :ok, fn path, :ok ->
      case File.rm_rf(path) do
        {:ok, _removed} -> {:cont, :ok}
        {:error, reason, file} -> {:halt, {:error, {:prune_failed, file, reason}}}
      end
    end)
  end

  defp earlier_staging do
    ours = staging_prefix()

    root()
    |> Path.join(".staging-*")
    |> Path.wildcard(match_dot: true)
    |> Enum.reject(&String.starts_with?(Path.basename(&1), ours))
  end

  # Staging names carry the engine's OS pid, so one run's are told from another's.
  defp staging_prefix, do: ".staging-#{System.pid()}-"

  defp other_folders(keep) do
    for revision <- Path.wildcard(Path.join([root(), @engine, "*"])),
        folder <- under(revision),
        folder != keep,
        do: folder
  end

  # A revision other than this build's goes whole; in this one, every pack but
  # the one kept.
  defp under(revision) do
    if Path.basename(revision) == @revision,
      do: Path.wildcard(Path.join(revision, "*")),
      else: [revision]
  end

  defp files(pack), do: [{pack <> ".tzf.gz", @model_file}, {@vad_gzip, @vad_file}]

  # Staging sits beside the packs (same filesystem), so the last step is one
  # atomic rename: either the whole checked pack is there or none of it. Its
  # name is new in this run of the engine, but an earlier run under the same OS
  # pid that stopped mid-install may have left one by it: it is emptied first.
  defp stage(pack, catalog, opts) do
    staging = Path.join(root(), staging_prefix() <> "#{System.unique_integer([:positive])}")

    with {:ok, _removed} <- File.rm_rf(staging),
         :ok <- File.mkdir_p(staging),
         :ok <- fetch_all(files(pack), staging, catalog, opts),
         :ok <- File.mkdir_p(Path.dirname(dir(pack))),
         :ok <- replace(staging, dir(pack)) do
      :ok
    else
      {:error, reason, file} ->
        {:error, {:staging_failed, file, reason}}

      {:error, reason} ->
        _ = File.rm_rf(staging)
        {:error, reason}
    end
  end

  # A leftover folder at the destination is by definition incomplete, since
  # `installed?/1` was false: it goes.
  defp replace(staging, dir) do
    _ = File.rm_rf(dir)
    File.rename(staging, dir)
  end

  defp fetch_all(files, staging, catalog, opts) do
    Enum.reduce_while(files, :ok, fn {gzip, name}, :ok ->
      case fetch(gzip, name, staging, catalog, opts) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp fetch(gzip, name, staging, catalog, opts) do
    {sha256, bytes} = Map.fetch!(catalog, gzip)
    zipped = Path.join(staging, gzip)
    progress = Keyword.get(opts, :progress, fn _bytes -> :ok end)
    req_options = Keyword.get(opts, :req_options, [])

    with :ok <- StreamDownload.download(@source <> gzip, zipped, req_options, progress),
         :ok <- check_size(zipped, gzip, bytes),
         :ok <- check(zipped, gzip, sha256),
         :ok <- gunzip(zipped, Path.join(staging, name)) do
      File.rm(zipped)
    end
  end

  defp check_size(path, gzip, bytes) do
    case File.stat(path) do
      {:ok, %File.Stat{size: ^bytes}} -> :ok
      {:ok, %File.Stat{size: size}} -> {:error, {:size_mismatch, gzip, bytes, size}}
      {:error, reason} -> {:error, {:download_unreadable, gzip, reason}}
    end
  end

  defp check(path, gzip, sha256) do
    case StreamDownload.check_sha256(path, sha256) do
      :ok ->
        :ok

      {:error, {:sha256_mismatch, expected: expected, actual: actual}} ->
        {:error, {:checksum_mismatch, gzip, expected, actual}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Inflated a piece at a time, so a pack is never whole in memory. The file
  # was checked against its pin before this reads a byte of it.
  defp gunzip(zipped, unzipped) do
    with {:ok, input} <- File.open(zipped, [:read, :binary, :raw]) do
      try do
        inflate_into(input, unzipped)
      after
        File.close(input)
      end
    end
  end

  defp inflate_into(input, unzipped) do
    with {:ok, output} <- File.open(unzipped, [:write, :binary, :raw]) do
      z = :zlib.open()

      try do
        :ok = :zlib.inflateInit(z, 31)
        result = inflate_pieces(z, input, output)
        :ok = :zlib.inflateEnd(z)
        result
      after
        :zlib.close(z)
        File.close(output)
      end
    end
  end

  defp inflate_pieces(z, input, output) do
    case :file.read(input, @chunk_bytes) do
      {:ok, piece} -> write_inflated(z, input, output, piece)
      :eof -> :ok
      {:error, reason} -> {:error, {:unzip_failed, reason}}
    end
  end

  defp write_inflated(z, input, output, piece) do
    case :file.write(output, :zlib.inflate(z, piece)) do
      :ok -> inflate_pieces(z, input, output)
      {:error, reason} -> {:error, {:unzip_failed, reason}}
    end
  end
end
