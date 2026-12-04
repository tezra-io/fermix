defmodule FermixCore.Plugins.Dist.Installer do
  @moduledoc """
  Installs plugins from the catalog index: the ordered, fail-loud pipeline
  (resolve → compat gate → download → sha256 → cosign → extract+guard →
  validate tree → tree_digest_v2 → retain remote evidence → atomic activate →
  record lockfile), plus uninstall and gc.

  Serialization (§7): every mutating op (`run_install`/`run_uninstall`/`run_gc`)
  runs under the cross-VM `Dist.Lock`, so a CLI VM and the daemon VM sharing
  one `$FERMIX_HOME` cannot interleave. The GenServer exists only for boot
  hygiene: in every boot it makes the store's directories, and in the home's
  daemon's it runs the transient sweep (`:sweep`, which
  `FermixCore.Application` passes; a process started without it does not
  sweep). The sweep deletes every token file under `run/`, which
  a running daemon's signed-in plugins read, and the store lock that keeps it
  off an install in flight does not cover them; so no other boot (`fermix
  memory`, a supervised `fermix setup`, a source run) runs it, whether or not
  a daemon serves the home. Mutations are plain functions callable from any
  VM.

  Seams (injected in tests, real impls in prod): `:fetcher` (a `Dist.Fetcher`),
  `:verifier` (a `Dist.Verifier`), and the index via `:index_opts`.
  """

  use GenServer

  import Bitwise, only: [&&&: 2]

  require Logger

  alias Fermix.CLI.Upgrade.Manifest
  alias FermixCore.Net.StreamDownload
  alias FermixCore.Plugins.Dist.Archive
  alias FermixCore.Plugins.Dist.Fetcher.Http, as: FetcherHttp
  alias FermixCore.Plugins.Dist.Index
  alias FermixCore.Plugins.Dist.Lock
  alias FermixCore.Plugins.Dist.Provenance
  alias FermixCore.Plugins.Dist.RuntimeProbe
  alias FermixCore.Plugins.Dist.SafeRm
  alias FermixCore.Plugins.Dist.Store
  alias FermixCore.Plugins.Dist.Telemetry
  alias FermixCore.Plugins.Dist.TreeDigest
  alias FermixCore.Plugins.Dist.Verifier.Cosign, as: VerifierCosign
  alias FermixCore.Plugins.Registry
  alias FermixCore.Setup.ConfigStore

  @allowed_top ~w(plugin.json skills assets bin src CHANGELOG.md README.md LICENSE yanked.json)
  @runtime_ecosystem ~w(package.json package-lock.json pyproject.toml uv.lock requirements.txt mix.exs mix.lock)

  # A `remote_mcp` artifact is data: a manifest, docs, skills, and assets. The
  # runtime is a hosted endpoint, so there is nothing local to execute — no
  # `src/`, no `bin/`, no ecosystem/lock file (§12 Stage 2).
  @remote_allowed_top ~w(plugin.json skills assets CHANGELOG.md README.md LICENSE yanked.json)

  # --- GenServer (boot hygiene: the store's directories, the daemon's sweep) ---

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, config} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, config, name: name)
  end

  @impl true
  def init(config) do
    root = resolve_root(config)
    Store.ensure!(root)
    :ok = boot_sweep(root, Keyword.get(config, :sweep, false))
    {:ok, config}
  end

  # Only the home's daemon sweeps: what the sweep takes for an ended run's
  # leftovers is, beside a running daemon, that daemon's own.
  defp boot_sweep(root, true), do: sweep_under_lock(root)
  defp boot_sweep(_root, false), do: :ok

  # Boot hygiene: GC staging leftovers and run tokens from a crashed prior
  # run. Under the cross-VM lock with a small bounded budget — a held lock
  # means another VM is mid-pipeline and its live staging must not be swept;
  # skip and let the next boot collect.
  defp sweep_under_lock(root) do
    lock = Store.paths(root).lock
    sweep = fn -> Store.sweep_transient!(root) end

    case Lock.with_lock(lock, sweep, attempts: 5, delay_ms: 20) do
      :ok ->
        :ok

      {:error, :lock_unavailable} ->
        Logger.info("Plugin store busy at boot — skipping transient sweep")
        :ok
    end
  end

  # --- entry points (CLI and daemon alike): each takes the cross-VM lock ---

  @doc """
  Resolve, fetch, verify, extract, and activate a plugin from the index.
  Returns `{:ok, :installed | :already_installed}` or `{:error, reason}`. The
  whole pipeline runs under the cross-VM store lock.
  """
  @spec run_install(String.t(), keyword()) :: {:ok, atom()} | {:error, term()}
  def run_install(name, opts \\ []) when is_binary(name) do
    root = resolve_root(opts)
    with_store_lock(root, opts, fn -> pipeline(name, root, opts) end)
  end

  @spec run_uninstall(String.t(), keyword()) :: :ok | {:error, term()}
  def run_uninstall(name, opts \\ []) when is_binary(name) do
    root = resolve_root(opts)
    started = Telemetry.start()
    version = Store.active_version(root, name)
    result = with_store_lock(root, opts, fn -> Store.uninstall(root, name) end)
    Telemetry.emit(:uninstall, name, version, result, started)
    result
  end

  @spec run_gc(keyword()) :: :ok | {:error, term()}
  def run_gc(opts \\ []) do
    root = resolve_root(opts)
    started = Telemetry.start()
    result = with_store_lock(root, opts, fn -> Store.gc(root) end)
    Telemetry.emit(:gc, nil, nil, result, started)
    result
  end

  defp with_store_lock(root, opts, fun) do
    Store.ensure!(root)
    Lock.with_lock(Store.paths(root).lock, fun, Keyword.get(opts, :lock_opts, []))
  end

  # --- the pipeline (lock-free core, shared by CLI + daemon) ---

  defp pipeline(name, root, opts) do
    started = Telemetry.start()
    {version, result} = resolve_and_install(name, root, opts)
    Telemetry.emit(:install, name, version, result, started)
    result
  end

  defp resolve_and_install(name, root, opts) do
    with :ok <- refuse_bundled(name),
         {:ok, plugin} <- find_plugin(name, opts),
         version = requested_version(plugin, opts),
         {:ok, version_entry} <- find_version(plugin, version),
         :ok <- refuse_yanked(plugin, version),
         :ok <- check_compat(version_entry, opts) do
      {version, maybe_install(name, version, plugin, version_entry, root, opts)}
    else
      {:error, _reason} = error -> {nil, error}
    end
  end

  # A bundled plugin ships inside the Fermix binary — it is never installable
  # from the index; a name may not exist in both sets (§8).
  defp refuse_bundled(name) do
    case Registry.bundled_names() do
      {:ok, names} ->
        if name in names, do: {:error, {:bundled_plugin, name}}, else: :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp maybe_install(name, version, _plugin, version_entry, root, opts) do
    # Resolve the host-target artifact first so the idempotency check compares
    # the lockfile SHA against the artifact that would actually be installed —
    # not the first artifact in the index (which can differ on a multi-target
    # plugin, making re-enable re-download every time).
    with {:ok, artifact} <- resolve_artifact(version_entry, opts) do
      install_or_reactivate(name, version, version_entry, artifact, root, opts)
    end
  end

  defp install_or_reactivate(name, version, version_entry, artifact, root, opts) do
    force? = Keyword.get(opts, :force, false)

    if not force? and already_installed?(root, name, version, artifact) do
      with :ok <- Store.activate(root, name, version), do: {:ok, :already_installed}
    else
      fetch_verify_install(name, version, version_entry, artifact, root, opts)
    end
  end

  defp fetch_verify_install(name, version, version_entry, artifact, root, opts) do
    work = Path.join(Store.paths(root).staging, "#{name}-#{version}")
    SafeRm.rm_rf(work, root)
    File.mkdir_p!(work)

    try do
      do_fetch_verify_install(name, version, version_entry, artifact, root, work, opts)
    after
      SafeRm.rm_rf(work, root)
    end
  end

  defp do_fetch_verify_install(name, version, version_entry, artifact, root, work, opts) do
    tgz = Path.join(work, "artifact.tgz")
    sig = Path.join(work, "artifact.sig")
    cert = Path.join(work, "artifact.pem")
    tree = Path.join(work, "tree")

    material = %{
      root: root,
      name: name,
      version: version,
      artifact: artifact,
      archive: tgz,
      sig: sig,
      cert: cert
    }

    with :ok <- download_all(artifact, tgz, sig, cert, opts),
         :ok <- check_sha(tgz, artifact),
         :ok <- verify_sig(tgz, sig, cert, name, version, opts),
         :ok <- Archive.extract(tgz, tree),
         {:ok, manifest} <- read_manifest(tree),
         :ok <- check_identity(manifest, name, version),
         rule = content_rule(manifest),
         :ok <- check_boundary(tree, rule),
         {:ok, plugin} <- decode_staged_manifest(manifest, tree),
         :ok <- probe_runtime(plugin, tree, opts),
         {:ok, tree_digest} <- TreeDigest.digest_tree(tree),
         # Both digests are read off the staged tree: `install_tree/4` renames
         # it away, so nothing below can hash it.
         digests = %{h1: Store.h1(tree), tree_digest_v2: tree_digest},
         :ok <- retain_evidence(rule, material),
         :ok <- Store.install_tree(root, name, version, tree) do
      record(root, name, version, artifact, version_entry, digests)
    end
  end

  # --- pipeline steps ---

  defp find_plugin(name, opts) do
    with {:ok, index} <- Index.load(Keyword.get(opts, :index_opts, [])) do
      case Index.find(index, name) do
        nil -> {:error, {:unknown_plugin, name}}
        plugin -> {:ok, plugin}
      end
    end
  end

  defp requested_version(plugin, opts) do
    case Keyword.get(opts, :version, :latest) do
      :latest -> plugin.latest
      version -> version
    end
  end

  defp find_version(plugin, version) do
    case Enum.find(plugin.versions, &(&1.version == version)) do
      nil -> {:error, {:version_not_found, plugin.name, version}}
      entry -> {:ok, entry}
    end
  end

  defp refuse_yanked(plugin, version) do
    if version in plugin.yanked, do: {:error, {:yanked, plugin.name, version}}, else: :ok
  end

  defp check_compat(version_entry, opts) do
    core = Keyword.get(opts, :core_version, Store.core_version())

    case Store.compatible?(version_entry, core) do
      :ok -> :ok
      {:error, reason} -> {:error, {:incompatible, reason}}
    end
  end

  # Installed = the lockfile records this version+sha AND the version dir is
  # actually present. The dir check heals a crash that left the lockfile entry
  # from a prior install but no tree (e.g. a force-reinstall that died between
  # removing the old dir and renaming the new one) — re-run the pipeline rather
  # than activate a void symlink.
  defp already_installed?(root, name, version, artifact) do
    case Map.get(Store.installed(root), name) do
      %{"version" => ^version, "sha256" => sha} ->
        sha == artifact.sha256 and File.dir?(Store.version_dir(root, name, version))

      _ ->
        false
    end
  end

  defp resolve_artifact(version_entry, opts) do
    with {:ok, target} <- target_for(opts) do
      case Index.target_artifact(version_entry, target) do
        nil -> {:error, {:no_build_for_target, target}}
        artifact -> {:ok, artifact}
      end
    end
  end

  defp target_for(opts) do
    case Keyword.get(opts, :target) do
      target when is_binary(target) -> {:ok, target}
      nil -> host_target()
    end
  end

  defp download_all(artifact, tgz, sig, cert, opts) do
    fetcher = Keyword.get(opts, :fetcher, FetcherHttp)

    with :ok <- fetcher.fetch(artifact.url, tgz),
         :ok <- fetcher.fetch(artifact.sig_url, sig) do
      fetcher.fetch(artifact.cert_url, cert)
    end
  end

  defp check_sha(tgz, artifact) do
    case StreamDownload.check_sha256(tgz, artifact.sha256) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp verify_sig(tgz, sig, cert, name, version, opts) do
    verifier = Keyword.get(opts, :verifier, VerifierCosign)

    case verifier.verify(tgz, sig, cert, name: name, version: version) do
      :ok -> :ok
      {:error, reason} -> {:error, {:verification_failed, reason}}
    end
  end

  defp check_identity(manifest, name, version) do
    cond do
      manifest["name"] != name ->
        {:error, {:manifest_name_mismatch, manifest["name"], name}}

      manifest["version"] != version ->
        {:error, {:manifest_version_mismatch, manifest["version"], version}}

      true ->
        :ok
    end
  end

  # Which content rule the artifact is judged by. `:remote` is data-only;
  # `:local_runtime` additionally allows the ecosystem/lock files a local
  # server needs; `:declarative` is the plain HTTP-rail plugin.
  defp content_rule(manifest) do
    runtime = manifest["runtime"]

    cond do
      Provenance.remote_runtime?(runtime) -> :remote
      is_map(runtime) -> :local_runtime
      true -> :declarative
    end
  end

  defp check_boundary(tree, :remote) do
    with :ok <- check_top_level(tree, @remote_allowed_top, :remote_content_boundary_violation) do
      refuse_executables(tree)
    end
  end

  defp check_boundary(tree, :local_runtime),
    do: check_top_level(tree, @allowed_top ++ @runtime_ecosystem, :content_boundary_violation)

  defp check_boundary(tree, :declarative),
    do: check_top_level(tree, @allowed_top, :content_boundary_violation)

  defp check_top_level(tree, allowed, tag) do
    allowed = MapSet.new(allowed)

    case Enum.reject(File.ls!(tree), &(&1 in allowed)) do
      [] -> :ok
      [bad | _] -> {:error, {tag, bad}}
    end
  end

  # A remote artifact has no local execution path, so an executable mode bit
  # anywhere in it is content that does not belong to its runtime kind — refuse
  # the install rather than store something a later code path could spawn.
  defp refuse_executables(tree) do
    tree
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.find(&executable_file?/1)
    |> case do
      nil -> :ok
      path -> {:error, {:remote_executable_file, Path.relative_to(path, tree)}}
    end
  end

  defp executable_file?(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> (mode &&& 0o111) != 0
      _other -> false
    end
  end

  # Single validation authority (§8): the staged tree must pass the same
  # `Registry.decode_manifest/2` the registry runs at load time — covering
  # required fields, tool naming/templates (SSRF, undeclared placeholders),
  # and interface assets — so a plugin that installs can never brick
  # `Registry.list/1` after activation.
  defp decode_staged_manifest(manifest, tree) do
    Registry.decode_manifest(manifest, Path.join(tree, "plugin.json"))
  end

  # mcp plugins declare a host runtime (M8 §8): probe it at install time so
  # a machine without Node/Python refuses loudly instead of enabling a
  # plugin whose child can never spawn. `:probe_opts` is the test seam.
  defp probe_runtime(%{runtime: runtime}, tree, opts) when is_map(runtime) do
    # A remote runtime's executable is the hosted endpoint — there is no host
    # command to resolve, so `RuntimeProbe` (the stdio/vendored contract) does
    # not apply to it.
    if Provenance.remote_runtime?(runtime),
      do: :ok,
      else: RuntimeProbe.probe(runtime, tree, Keyword.get(opts, :probe_opts, []))
  end

  defp probe_runtime(_plugin, _tree, _opts), do: :ok

  # Remote runtimes retain provenance evidence (§9.3): the material the startup
  # gate re-verifies — the archive, its published checksum, and the publisher
  # signature/certificate. Local runtimes retain nothing; the gate is
  # remote-only.
  defp retain_evidence(:remote, material) do
    Provenance.retain(material.root, material.name, material.version, %{
      archive: material.archive,
      sig: material.sig,
      cert: material.cert,
      sha256: material.artifact.sha256
    })
  end

  defp retain_evidence(_rule, _material), do: :ok

  defp record(root, name, version, artifact, version_entry, digests) do
    Store.record(root, name, %{
      "version" => version,
      "sha256" => artifact.sha256,
      # `h1` is the legacy digest, written for continuity with entries this
      # core already reads; `tree_digest_v2` is the one every new install is
      # judged by (§9.3). Pre-M27 entries carry only `h1` and are never
      # migrated in place — they retire by attrition.
      "h1" => digests.h1,
      "tree_digest_v2" => digests.tree_digest_v2,
      "plugin_api" => Map.get(version_entry, :plugin_api) || Map.get(version_entry, "plugin_api"),
      "min_core_version" =>
        Map.get(version_entry, :min_core_version) ||
          Map.get(version_entry, "min_core_version"),
      "verified_at" => DateTime.utc_now() |> DateTime.to_iso8601()
    })
    |> case do
      :ok -> {:ok, :installed}
      error -> error
    end
  end

  # --- helpers ---

  defp read_manifest(tree) do
    with {:ok, body} <- File.read(Path.join(tree, "plugin.json")),
         {:ok, manifest} when is_map(manifest) <- Jason.decode(body) do
      {:ok, manifest}
    else
      {:ok, _non_map} -> {:error, :manifest_not_object}
      {:error, %Jason.DecodeError{}} -> {:error, :manifest_invalid_json}
      {:error, :enoent} -> {:error, :manifest_missing}
      other -> other
    end
  end

  defp host_target do
    case Manifest.target_for_host() do
      {:ok, {os, arch}} -> {:ok, "#{os}-#{arch}"}
      {:error, reason} -> {:error, {:host_unsupported, reason}}
    end
  end

  defp resolve_root(opts) do
    Keyword.get(opts, :root) || ConfigStore.workspace_paths().plugins
  end
end
