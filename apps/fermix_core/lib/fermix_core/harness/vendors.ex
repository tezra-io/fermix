defmodule FermixCore.Harness.Vendors do
  @moduledoc """
  Network-free detection of the coding-harness vendor CLIs (design §7.3, §8.3).

  For each vendor this resolves the binary (absolute, via `PATH`), probes its
  version with a bounded subprocess, and reads a network-free auth state from the
  operator's own CLI config — never a network call, never a keychain read. What the
  program is called, where its files are and what they say is the harness's own
  answer (`FermixCore.Coding.Harness`); how they are found is here, once, for Code
  and for the runs started once.

  A config folder is found through `Harness.Identity`, so detection reads the store a
  run will use: an operator who exports `CODEX_HOME` or `CLAUDE_CONFIG_DIR` keeps
  credentials somewhere Fermix's own config never names, and reporting on the default
  while running against theirs is how readiness comes out green on a host that refuses.

  Doctor and the setup page show what it finds (binary, auth, version). Tests inject
  `:find_executable`, `:supervised`, and the config-dir overrides to stay hermetic.

  ## What a chat or a job can start

  `@adapters` is the one list of it: each harness by the adapter that runs it once
  (`FermixCore.Harness.Adapter`), in the order they are offered. To add one, write its
  adapter and add its line here. (The table of these runs, `harness_runs` in `Memory.Repo`,
  takes a run of any harness Code knows, which `FermixCore.Harness.Ledger.admit/2` checks.)
  Whoever starts, offers or checks such a run asks this module, and `resolve/3` alone
  answers which harness a run starts. Once a run is a session of Code (M135), the answer is
  `FermixCore.Coding.Harnesses`', and this list goes.

  A caller hands in another list as `:adapters`, and other coding harness settings than the
  home's as `:config`.
  """

  alias FermixCore.Coding.Executor.CodexAccount
  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Harness.Adapters
  alias FermixCore.Harness.Config
  alias FermixCore.Harness.Identity
  alias FermixCore.RawFile

  @adapters [Adapters.CodexExec, Adapters.ClaudeHeadless]
  @version_timeout_ms 5_000

  @type auth_state :: :authenticated | :unverified | :absent

  @type detection :: %{
          vendor: String.t(),
          binary: String.t() | nil,
          available?: boolean(),
          version: String.t() | nil,
          auth: auth_state()
        }

  @typedoc "Why no harness starts (`resolve/3`)."
  @type refusal ::
          {:unknown_harness, String.t(), [String.t()]}
          | {:other_harness, named :: String.t(), earlier :: String.t()}
          | {:harness_unnamed, [String.t()]}
          | :cli_unavailable

  @doc "The adapters of the harnesses a chat or a job can start, in their order."
  @spec adapters(keyword()) :: [module()]
  def adapters(opts \\ []) when is_list(opts), do: Keyword.get(opts, :adapters, @adapters)

  @doc "The names of the harnesses a chat or a job can start, in their order."
  @spec vendors(keyword()) :: [String.t()]
  def vendors(opts \\ []) when is_list(opts), do: opts |> adapters() |> Enum.map(& &1.vendor())

  @doc "The adapter that runs the harness of that name once, `:error` where none does."
  @spec adapter(String.t(), keyword()) :: {:ok, module()} | :error
  def adapter(vendor, opts \\ []) when is_binary(vendor) and is_list(opts) do
    case Enum.find(adapters(opts), &(&1.vendor() == vendor)) do
      nil -> :error
      adapter -> {:ok, adapter}
    end
  end

  @doc "Detects every harness this computer offers (`Harnesses.names/1`), keyed by its name."
  @spec detect_all(keyword()) :: %{optional(String.t()) => detection()}
  def detect_all(opts \\ []) when is_list(opts) do
    Map.new(Harnesses.names(opts), fn vendor -> {vendor, detect(vendor, opts)} end)
  end

  @doc "Whether the vendor CLI binary is present on `PATH`."
  @spec available?(String.t(), keyword()) :: boolean()
  def available?(vendor, opts \\ []) when is_binary(vendor) and is_list(opts) do
    find_executable(opts).(program(vendor)) not in [nil, false]
  end

  @doc """
  The harness the owner chose as the default (`FermixCore.Harness.Config.default_vendor/1`),
  nil where they chose none or one that no chat or job can start, which says nothing of these.
  """
  @spec run_default(keyword()) :: String.t() | nil
  def run_default(opts \\ []) when is_list(opts) do
    config =
      Keyword.get_lazy(opts, :config, fn -> Application.get_env(:fermix_core, :harness, []) end)

    name = Config.default_vendor(config)
    if name in vendors(opts), do: name
  end

  @doc """
  Which harness does a run start? `named` is the one it was asked for, nil for none, and
  `earlier` the one that did the run it goes on from, nil for a new run.

  A run that goes on from another keeps its harness. Else it is the one named, else the
  owner's default where its program is there, else the only one whose program is. Where that
  leaves several, or the name is not on the list, it is refused, never picked. One that is
  named is answered whether or not its program is there: the run's own plan says so.
  """
  @spec resolve(String.t() | nil, String.t() | nil, keyword()) ::
          {:ok, String.t()} | {:error, refusal()}
  def resolve(named, earlier, opts) when is_list(opts) do
    with :ok <- on_the_list(named, opts),
         :ok <- on_the_list(earlier, opts),
         do: pick(named, earlier, opts)
  end

  defp on_the_list(nil, _opts), do: :ok

  defp on_the_list(name, opts) when is_binary(name) do
    names = vendors(opts)
    if name in names, do: :ok, else: {:error, {:unknown_harness, name, names}}
  end

  defp pick(nil, nil, opts), do: unnamed(found(opts), run_default(opts))
  defp pick(nil, earlier, _opts), do: {:ok, earlier}
  defp pick(named, earlier, _opts) when earlier in [nil, named], do: {:ok, named}
  defp pick(named, earlier, _opts), do: {:error, {:other_harness, named, earlier}}

  defp unnamed([], _default), do: {:error, :cli_unavailable}
  defp unnamed([only], _default), do: {:ok, only}

  defp unnamed(several, default) do
    if default in several, do: {:ok, default}, else: {:error, {:harness_unnamed, several}}
  end

  @doc "What the one who asked is told of a refusal: what to name, or what stands in the way."
  @spec refusal(refusal()) :: String.t()
  def refusal({:unknown_harness, name, names}),
    do:
      "There is no coding harness #{inspect(name)} to start. The ones there are: #{said(names)}."

  def refusal({:other_harness, named, earlier}) do
    [named, earlier] = Enum.map([named, earlier], &Harnesses.label/1)

    "This run goes on from a run of #{earlier}, so it cannot start #{named}. Leave `harness` " <>
      "out to go on with #{earlier}, or have the owner ask for a new run with #{named}."
  end

  def refusal({:harness_unnamed, names}) do
    "Several coding harnesses are installed and none is the default, so nothing was started. " <>
      "Name one as `harness`: #{said(names)}."
  end

  def refusal(:cli_unavailable), do: "The vendor CLI is not installed or not on PATH."

  @doc "Those harnesses as a model reads them: each name with what people call it."
  @spec said([String.t()]) :: String.t()
  def said(names) when is_list(names),
    do: Enum.map_join(names, ", ", &"`#{&1}` (#{Harnesses.label(&1)})")

  @doc "The harnesses a chat or a job can start whose program is there (`detected?/2`)."
  @spec found(keyword()) :: [String.t()]
  def found(opts \\ []) when is_list(opts),
    do: opts |> vendors() |> Enum.filter(&detected?(&1, opts))

  @doc """
  The adapters of the harnesses a chat is offered: of those whose program is there
  (`found/1`). Where none is, no run tool is seeded (`Capabilities.BuiltinSeeder`) and no
  chat is offered one, so whoever describes the tool all the same has the whole list.
  """
  @spec offered(keyword()) :: [module()]
  def offered(opts \\ []) when is_list(opts) do
    found = found(opts)

    case Enum.filter(adapters(opts), &(&1.vendor() in found)) do
      [] -> adapters(opts)
      offered -> offered
    end
  end

  @doc """
  Whether `vendor`'s CLI is found, the way a run's start and the coding store
  (`Harness.MachineStore`) ask: by `:find_executable` where a caller hands one in, by the
  `:harness_vendor_detector` seam where it is set (the static stub `config/test.exs`
  installs so `mix test` never spawns a CLI probe), else the boot-cheap `available?/1` PATH
  lookup.
  """
  @spec detected?(String.t(), keyword()) :: boolean()
  def detected?(vendor, opts \\ []) when is_binary(vendor) and is_list(opts) do
    detector = Application.get_env(:fermix_core, :harness_vendor_detector)

    if is_function(detector, 0) and not Keyword.has_key?(opts, :find_executable),
      do: snapshot_available?(detector.(), vendor),
      else: available?(vendor, opts)
  end

  defp snapshot_available?(detections, vendor) do
    case Map.get(detections, vendor) do
      %{available?: available?} -> available?
      _absent -> false
    end
  end

  @doc """
  Resolves the vendor CLI to an absolute path at call time — no version probe,
  no auth read (unlike `detect/2`), so it is safe on a hot path.

  A miss is `{:error, :cli_unavailable}`. Tests inject `:find_executable`.
  """
  @spec binary(String.t(), keyword()) :: {:ok, String.t()} | {:error, :cli_unavailable}
  def binary(vendor, opts \\ []) when is_binary(vendor) and is_list(opts) do
    case find_executable(opts).(program(vendor)) do
      path when is_binary(path) and path != "" -> {:ok, path}
      _absent -> {:error, :cli_unavailable}
    end
  end

  @doc "Detects one vendor: binary, availability, version, and network-free auth state."
  @spec detect(String.t(), keyword()) :: detection()
  def detect(vendor, opts \\ []) when is_binary(vendor) and is_list(opts) do
    binary =
      case find_executable(opts).(program(vendor)) do
        path when is_binary(path) and path != "" -> path
        _absent -> nil
      end

    %{
      vendor: vendor,
      binary: binary,
      available?: not is_nil(binary),
      version: version(vendor, binary, opts),
      auth: auth_state(vendor, opts)
    }
  end

  @doc """
  Whether a Codex CLI sign-in file carries a non-empty ChatGPT refresh token:
  a ChatGPT sign-in, which onboarding can adopt as a provider (an API-key
  sign-in cannot be). Never refreshes, never reads past the file.
  """
  @spec codex_chatgpt_signed_in?(Path.t()) :: boolean()
  def codex_chatgpt_signed_in?(auth_path) when is_binary(auth_path),
    do: CodexAccount.kept(auth_path) == :chatgpt

  defp program(vendor), do: Harnesses.fetch!(vendor).profile().program

  @doc "One bounded version line from the resolved CLI in the execution profile."
  @spec version(String.t(), String.t() | nil, keyword()) :: String.t() | nil
  def version(vendor, nil, opts) when is_binary(vendor) and is_list(opts), do: nil

  def version(vendor, binary, opts)
      when is_binary(vendor) and is_binary(binary) and is_list(opts) do
    case probe_version(vendor, binary, opts) do
      {:ok, line} -> line
      {:error, _reason} -> nil
    end
  end

  @spec probe_version(String.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def probe_version(vendor, binary, opts)
      when is_binary(vendor) and is_binary(binary) and is_list(opts) do
    timeout = Keyword.get(opts, :version_timeout_ms, @version_timeout_ms)

    with {:ok, spec} <-
           Native.setup(vendor, binary, ["--version"], Keyword.put(opts, :timeout_ms, timeout)),
         {:ok, %{exit: 0, stdout: out, truncated?: false}} <- Native.run(spec, opts),
         line when is_binary(line) <- first_line(out) do
      {:ok, line}
    else
      {:error, reason} -> {:error, reason}
      {:ok, ended} -> {:error, Native.unanswered(:unverified_cli, ended)}
      nil -> {:error, :unverified_cli}
    end
  end

  defp first_line(out) do
    case out |> String.split("\n", trim: true) |> List.first() do
      line when is_binary(line) -> String.trim(line)
      _empty -> nil
    end
  end

  @doc """
  The vendor's network-free sign-in state, read from its own config dir: file
  reads only, never a subprocess, a network call or the keychain, so it is safe
  where `detect/2`'s version probe is not (a watcher follow-up's readiness).
  Tests inject the folder by its option (`:codex_home`, `:claude_config_dir`).
  """
  @spec auth_state(String.t(), keyword()) :: auth_state()
  def auth_state(vendor, opts) when is_binary(vendor) and is_list(opts),
    do: Harnesses.fetch!(vendor).sign_in_state(Identity.profile_dir(vendor, opts))

  @doc """
  The file `vendor` keeps its sign-in in, where it is there, else nil (Claude Code on
  a Mac, whose sign-in is in the Keychain, which Fermix never reads, or a harness that
  names no such file). The path is read the way `auth_state/2` reads it, and only its
  stat is ever compared (`Harness.SignIn`), never its contents.
  """
  @spec sign_in_file(String.t(), keyword()) :: Path.t() | nil
  def sign_in_file(vendor, opts) when is_binary(vendor) and is_list(opts) do
    name = Harnesses.fetch!(vendor).profile().sign_in_file
    file = name && Path.join(Identity.profile_dir(vendor, opts), name)
    if file && File.regular?(file), do: file
  end

  @doc """
  The files `vendor`'s CLI reads its models, permission modes, effort and policy
  from, besides its sign-in and the project's own (`Harness.VendorConfig`): the
  owner's settings in its config dir, and what the machine's administrator set.
  The paths of both macOS and Linux are named, whether or not a file is there,
  so one that appears is a change; every `.json` in a drop-in folder is named too.
  Which they are is the harness's own answer (`c:FermixCore.Coding.Harness.profile/0`).
  Reads one directory. Tests inject `:system_root`, the folder the machine's paths are
  under.
  """
  @spec settings_files(String.t(), keyword()) :: [Path.t()]
  def settings_files(vendor, opts) when is_binary(vendor) and is_list(opts) do
    dir = Identity.profile_dir(vendor, opts)
    Enum.flat_map(Harnesses.fetch!(vendor).profile().settings, &settings_at(&1, dir, opts))
  end

  defp settings_at({:folder, name}, dir, _opts), do: [Path.join(dir, name)]
  defp settings_at({:system, path}, _dir, opts), do: [system_path(path, opts)]
  defp settings_at({:system_folder, path}, _dir, opts), do: drop_ins(system_path(path, opts))

  # A macOS configuration profile's settings, for every account and for this one.
  defp settings_at({:preferences, name}, _dir, opts) do
    all = system_path("Library/Managed Preferences", opts)

    case Keyword.get_lazy(opts, :user, &Identity.username/0) do
      nil -> [Path.join(all, name)]
      user -> [Path.join(all, name), Path.join([all, user, name])]
    end
  end

  defp drop_ins(folder) do
    case RawFile.ls(folder) do
      {:ok, names} ->
        for n <- Enum.sort(names), Path.extname(n) == ".json", do: Path.join(folder, n)

      {:error, _none} ->
        []
    end
  end

  defp system_path(path, opts), do: Path.join(Keyword.get(opts, :system_root, "/"), path)

  @doc """
  The models the signed-in Codex account offers, read from the list Codex itself
  caches in its config dir (`models_cache.json`, which Codex refreshes): a file
  read only. Each model is its `id` (what `-m` takes), the `name` Codex shows, and
  whether Codex lists it in its picker (`listed?`; a hidden one still runs). No
  file is `:no_codex_model_list`, since Codex writes it once it has listed the
  account's models; a file that cannot be read or decoded is its own refusal.
  Tests inject `:codex_home`.
  """
  @spec codex_models(keyword()) ::
          {:ok, [%{id: String.t(), name: String.t(), listed?: boolean()}]}
          | {:error, :no_codex_model_list | {:codex_model_list_unreadable, term()}}
  def codex_models(opts) when is_list(opts) do
    path = Path.join(Identity.profile_dir("codex", opts), "models_cache.json")

    with {:ok, body} <- read_model_list(path),
         {:ok, entries} <- decode_model_list(body) do
      collect_models(entries, [])
    end
  end

  defp read_model_list(path) do
    case File.read(path) do
      {:ok, body} -> {:ok, body}
      {:error, :enoent} -> {:error, :no_codex_model_list}
      {:error, reason} -> {:error, {:codex_model_list_unreadable, reason}}
    end
  end

  defp decode_model_list(body) do
    case Jason.decode(body) do
      {:ok, %{"models" => entries}} when is_list(entries) -> {:ok, entries}
      {:ok, _other} -> {:error, {:codex_model_list_unreadable, :no_models_key}}
      {:error, error} -> {:error, {:codex_model_list_unreadable, Exception.message(error)}}
    end
  end

  # An entry with no id is a list Fermix does not understand, never one to skip.
  defp collect_models([], acc), do: {:ok, Enum.reverse(acc)}

  defp collect_models([%{"slug" => id} = entry | rest], acc) when is_binary(id) and id != "" do
    model = %{
      id: id,
      name: model_name(entry, id),
      listed?: Map.get(entry, "visibility") != "hide"
    }

    collect_models(rest, [model | acc])
  end

  defp collect_models([_entry | _rest], _acc),
    do: {:error, {:codex_model_list_unreadable, :entry_without_id}}

  defp model_name(%{"display_name" => name}, _id) when is_binary(name) and name != "", do: name
  defp model_name(_entry, id), do: id

  defp find_executable(opts), do: Keyword.get(opts, :find_executable, &System.find_executable/1)
end
