defmodule FermixCore.Sandbox.PathPolicy do
  @moduledoc """
  Path resolution and containment checks for sandbox-owned operations.
  """

  alias FermixCore.Harness.Identity
  alias FermixCore.Sandbox.Config
  alias FermixCore.Sandbox.Mode
  alias FermixCore.Setup.ConfigStore

  # `.config/fermix` holds a Linux service's env file, where its secrets live.
  @protected_home_dirs ~w(.ssh .aws .gnupg .docker .kube .codex .anthropic .config/fermix)
  # Tokens that sit beside ordinary config (and gcloud's `legacy_credentials`
  # folder), protected by name so the config next to them stays reachable. gh's
  # `hosts.yml` is not here: gh cannot start without reading it, and on a Mac
  # its token lives in the keychain.
  @protected_home_files ~w(
    .npmrc .netrc .git-credentials .config/git/credentials .config/gcloud/credentials.db
    .config/gcloud/access_tokens.db .config/gcloud/legacy_credentials
    .config/gcloud/application_default_credentials.json
  )
  @os_roots ~w(/etc /usr /bin /sbin /System /Library)
  # An Always-On host's enrollment code (M75), which its first boot writes.
  @fermix_run_dir "/run/fermix"

  # The Mac app's browser pane keeps its websites' data under `~/Library`, by
  # bundle id (the released app and the dev build): the pane's
  # `WKWebsiteDataStore(forIdentifier:)` (cookies, storage, caches) under
  # `WebKit`, the app's own URL loading under `HTTPStorages`, `Caches` and
  # `Cookies`. A task that read it would hold the owner's signed-in sessions,
  # and one that wrote it could plant a cookie (M84 §9), as with the managed
  # Chrome's `browser/profiles`. Each entry also covers the files named after
  # it (`io.tezra.FermixPet.binarycookies`).
  @pane_library_dirs ~w(WebKit HTTPStorages Caches Cookies)
  @pane_bundle_ids ~w(io.tezra.FermixPet io.tezra.FermixPet.dev)

  # The daemon's own state under FERMIX_HOME, which no agent task reads or
  # writes through file tools: configuration and credentials (the settings and
  # this computer's own `machine.toml`, whose sandbox a task could otherwise
  # widen, the Linux file
  # secret store, setup tokens, the session-signing key, ACP and mobile
  # identities, a desktop's key, the Sign in with ChatGPT install id, plugin
  # token projections, browser profiles), the persona files
  # `/soul` curates, memory, grants, logs, traces and sockets. A new file of that
  # kind joins this list in the same change. Each entry also covers the files
  # named after it (see `protected?/2`).
  @protected_fermix_entries ~w(
    config.toml machine.toml auth.json grants logs traces memory.db daemon.sock
    secrets secret_key_base setup-token setup-launch-token.json acp_identities
    mobile device accessories plugins/run browser/profiles bootstrap acp.sock
    realtime.sock browser_bridge.sock companion.sock browser_host.sock
    native_host.sock chatgpt_host.json
  )

  @spec resolve_working_dir(String.t() | nil, Config.t(), map()) ::
          {:ok, String.t()} | {:error, term()}
  def resolve_working_dir(nil, config, context) when is_map(context) do
    resolve_working_dir(nil, config, context, protected_paths(config))
  end

  def resolve_working_dir(dir, config, context) when is_binary(dir) do
    resolve_working_dir(dir, config, context, protected_paths(config))
  end

  def resolve_working_dir(_dir, _config, _context), do: {:error, :invalid_working_dir}

  @spec resolve_working_dir(String.t() | nil, Config.t(), map(), [String.t()]) ::
          {:ok, String.t()} | {:error, term()}
  def resolve_working_dir(nil, config, context, protected_roots)
      when is_map(context) and is_list(protected_roots) do
    base = Map.get(context, :cwd)

    if is_binary(base) and allowed_path?(base, config, protected_roots) == :ok do
      {:ok, Path.expand(base)}
    else
      {:ok, Mode.default_working_dir(config)}
    end
  end

  def resolve_working_dir(dir, config, _context, protected_roots)
      when is_binary(dir) and is_list(protected_roots) do
    with {:ok, resolved} <- resolve(dir, Mode.default_working_dir(config)),
         :ok <- allowed_path?(resolved, config, protected_roots),
         true <- File.dir?(resolved) do
      {:ok, resolved}
    else
      false -> {:error, {:missing_working_dir, dir}}
      {:error, reason} -> {:error, reason}
    end
  end

  def resolve_working_dir(_dir, _config, _context, _protected_roots),
    do: {:error, :invalid_working_dir}

  @doc """
  Working-dir resolution with both root sets precomputed by the caller.

  Mirrors `resolve_working_dir/4` but also threads the `effective_roots` so a
  single call never re-runs `Mode.effective_roots/1`. Byte-identical to `/3`
  when given that arity's own `protected_roots`/`effective_roots`.
  """
  @spec resolve_working_dir(String.t() | nil, Config.t(), map(), [String.t()], [String.t()]) ::
          {:ok, String.t()} | {:error, term()}
  def resolve_working_dir(nil, config, context, protected_roots, effective_roots)
      when is_map(context) and is_list(protected_roots) and is_list(effective_roots) do
    base = Map.get(context, :cwd)

    if is_binary(base) and allowed_path?(base, config, protected_roots, effective_roots) == :ok do
      {:ok, Path.expand(base)}
    else
      {:ok, Mode.default_working_dir(config, effective_roots)}
    end
  end

  def resolve_working_dir(dir, config, _context, protected_roots, effective_roots)
      when is_binary(dir) and is_list(protected_roots) and is_list(effective_roots) do
    with {:ok, resolved} <- resolve(dir, Mode.default_working_dir(config, effective_roots)),
         :ok <- allowed_path?(resolved, config, protected_roots, effective_roots),
         true <- File.dir?(resolved) do
      {:ok, resolved}
    else
      false -> {:error, {:missing_working_dir, dir}}
      {:error, reason} -> {:error, reason}
    end
  end

  def resolve_working_dir(_dir, _config, _context, _protected_roots, _effective_roots),
    do: {:error, :invalid_working_dir}

  @spec resolve_write_path(String.t(), Config.t(), map()) :: {:ok, String.t()} | {:error, term()}
  def resolve_write_path(path, config, context) when is_binary(path),
    do: resolve_constrained_path(path, config, context)

  def resolve_write_path(_path, _config, _context), do: {:error, :invalid_path}

  @spec resolve_read_path(String.t(), Config.t(), map()) :: {:ok, String.t()} | {:error, term()}
  def resolve_read_path(path, config, context) when is_binary(path),
    do: resolve_constrained_path(path, config, context)

  def resolve_read_path(_path, _config, _context), do: {:error, :invalid_path}

  @doc """
  Read/write path resolution with both root sets precomputed by the caller.

  Same resolution and containment decision as `resolve_read_path/3` /
  `resolve_write_path/3`, but the invariant root sets are computed once by the
  caller instead of 2–3× per call. The requested target is still symlink/case
  resolved per call.
  """
  @spec resolve_read_path(String.t(), Config.t(), map(), [String.t()], [String.t()]) ::
          {:ok, String.t()} | {:error, term()}
  def resolve_read_path(path, config, context, protected_roots, effective_roots)
      when is_binary(path),
      do: resolve_constrained_path(path, config, context, protected_roots, effective_roots)

  def resolve_read_path(_path, _config, _context, _protected_roots, _effective_roots),
    do: {:error, :invalid_path}

  @spec resolve_write_path(String.t(), Config.t(), map(), [String.t()], [String.t()]) ::
          {:ok, String.t()} | {:error, term()}
  def resolve_write_path(path, config, context, protected_roots, effective_roots)
      when is_binary(path),
      do: resolve_constrained_path(path, config, context, protected_roots, effective_roots)

  def resolve_write_path(_path, _config, _context, _protected_roots, _effective_roots),
    do: {:error, :invalid_path}

  @doc """
  Resolve `path` under an already-resolved `base` and apply the containment
  gate with precomputed root sets — the per-candidate step for batch callers
  (e.g. `Sandbox.read_paths/3`) that resolved config/roots/base once.

  Fail-closed like `resolve_constrained_path/3`: a symlink/canonicalization
  error propagates and the caller must exclude the path (never fall back to the
  unresolved literal, which would be fail-open).
  """
  @spec check_under_base(String.t(), String.t(), Config.t(), [String.t()], [String.t()]) ::
          {:ok, String.t()} | {:error, term()}
  def check_under_base(path, base, config, protected_roots, effective_roots)
      when is_binary(path) and is_binary(base) and is_list(protected_roots) and
             is_list(effective_roots) do
    with {:ok, resolved} <- resolve(path, base),
         :ok <- allowed_path?(resolved, config, protected_roots, effective_roots) do
      {:ok, resolved}
    end
  end

  defp resolve_constrained_path(path, config, context) do
    with {:ok, base} <- resolve_working_dir(Map.get(context, :cwd), config, context),
         {:ok, resolved} <- resolve(path, base),
         :ok <- allowed_path?(resolved, config) do
      {:ok, resolved}
    end
  end

  defp resolve_constrained_path(path, config, context, protected_roots, effective_roots) do
    with {:ok, base} <-
           resolve_working_dir(
             Map.get(context, :cwd),
             config,
             context,
             protected_roots,
             effective_roots
           ) do
      check_under_base(path, base, config, protected_roots, effective_roots)
    end
  end

  @doc """
  The folder a path's leading `~` stands for here: this process's home, which
  every path a tool is given is resolved against (`~` and `~/…`), so a
  computer that says its folders from `~` says them as its tools read them
  (M97 §6.4, `Computers.Facts`).
  """
  @spec tilde_home() :: String.t()
  def tilde_home, do: System.user_home!()

  @spec allowed_path?(String.t(), Config.t()) :: :ok | {:error, term()}
  def allowed_path?(path, config) when is_binary(path) do
    allowed_path?(path, config, protected_paths(config))
  end

  def allowed_path?(_path, _config), do: {:error, :invalid_path}

  @spec allowed_path?(String.t(), Config.t(), [String.t()]) :: :ok | {:error, term()}
  def allowed_path?(path, config, protected_roots)
      when is_binary(path) and is_list(protected_roots) do
    expanded = canonical_path(path)

    cond do
      protected?(expanded, protected_roots) -> {:error, {:protected_path, expanded}}
      blocked_path?(expanded, config.blocked_roots) -> {:error, {:blocked_root, expanded}}
      under_effective_root?(expanded, config) -> :ok
      true -> {:error, {:outside_root, expanded}}
    end
  end

  def allowed_path?(_path, _config, _protected_roots), do: {:error, :invalid_path}

  @doc """
  Containment gate with both root sets precomputed by the caller.

  Same decision and identical `cond` order (protected → blocked → effective →
  outside) as `allowed_path?/3`, but the effective roots are supplied instead of
  recomputed via `Mode.effective_roots/1`. The deny *reason* is order-dependent,
  so this order must stay in lockstep with `/3`.
  """
  @spec allowed_path?(String.t(), Config.t(), [String.t()], [String.t()]) ::
          :ok | {:error, term()}
  def allowed_path?(path, config, protected_roots, effective_roots)
      when is_binary(path) and is_list(protected_roots) and is_list(effective_roots) do
    expanded = canonical_path(path)

    cond do
      protected?(expanded, protected_roots) -> {:error, {:protected_path, expanded}}
      blocked_path?(expanded, config.blocked_roots) -> {:error, {:blocked_root, expanded}}
      inside_any?(expanded, effective_roots) -> :ok
      true -> {:error, {:outside_root, expanded}}
    end
  end

  def allowed_path?(_path, _config, _protected_roots, _effective_roots),
    do: {:error, :invalid_path}

  # The daemon's own state is protected under this process's Fermix home and,
  # where the config names another, under that one too (the home a computer's
  # sandbox config names when it runs a tool for its server, M97 §6.4, which
  # `OsSandbox` already confines by `config.home`): never fewer paths.
  @spec protected_paths(Config.t()) :: [String.t()]
  def protected_paths(config) do
    named = protected_names(config)

    named
    |> resolve_each()
    |> Enum.zip_with(named, &resolved_or_expanded/2)
    |> Enum.uniq()
  end

  @doc """
  The paths of `protected_paths/1` as they are named, for a caller that refuses
  where one of them cannot be resolved (`resolve_all/1`).
  """
  @spec protected_names(Config.t()) :: [String.t()]
  def protected_names(%Config{os_home: os_home} = config) do
    @os_roots ++
      [@fermix_run_dir | credentials(os_home)] ++
      pane_website_data(os_home) ++
      Enum.flat_map(fermix_homes(config), &home_entries/1)
  end

  defp fermix_homes(%{home: home}) when is_binary(home) and home != "",
    do: Enum.uniq([ConfigStore.fermix_home(), home])

  defp fermix_homes(_config), do: [ConfigStore.fermix_home()]

  defp home_entries(home), do: Enum.map(@protected_fermix_entries, &Path.join(home, &1))

  @doc """
  The Mac app browser pane's website data folders, a subset of
  `protected_paths/1` that a command may not read either
  (`Sandbox.OsSandbox`), in every mode.
  """
  @spec pane_website_data_paths(Config.t()) :: [String.t()]
  def pane_website_data_paths(%Config{} = config),
    do: Enum.map(pane_website_data(config.os_home), &link_resolved_path/1)

  defp pane_website_data(os_home) do
    for dir <- @pane_library_dirs,
        id <- @pane_bundle_ids,
        do: Path.join([os_home, "Library", dir, id])
  end

  @doc "The owner's credential folders and files, a subset of `protected_paths/1`."
  @spec credential_paths(Config.t()) :: [String.t()]
  def credential_paths(%Config{} = config),
    do: Enum.map(credentials(config.os_home), &link_resolved_path/1)

  defp credentials(os_home) do
    Enum.map(@protected_home_dirs ++ @protected_home_files, &Path.join(os_home, &1)) ++
      vendor_credential_paths(os_home)
  end

  @doc """
  Whether `path` falls under one of `protected_roots`: the root itself, anything
  below it, or a sibling that extends its name with `.` or `-`, which is how the
  files beside a protected one are named (SQLite's `memory.db-wal`, `-shm` and
  `-journal`, `auth.json.tmp.N` and `auth.json.broken.TS`, `config.toml.pre-m5`,
  `.claude.json.backup`).

  Compared on the full Unicode case fold, the equivalence a case-insensitive
  APFS or HFS+ volume uses to open a name, so `.ssh` or `config.toml` spelled
  with a long s (U+017F), a sharp s (U+00DF) or an fi ligature (U+FB01) is still
  recognised, including a directory that does not exist yet.
  """
  @spec protected?(String.t(), [String.t()]) :: boolean()
  def protected?(path, protected_roots) when is_binary(path) and is_list(protected_roots) do
    folded = fold(path)
    Enum.any?(protected_roots, &covers?(folded, fold(&1)))
  end

  @spec canonical_path(String.t()) :: String.t()
  def canonical_path(path) when is_binary(path) do
    case resolve(path, "/") do
      {:ok, resolved} -> resolved
      {:error, _reason} -> Path.expand(path)
    end
  end

  @doc """
  `path` with its symlinks resolved and its casing kept, or the reason it could
  not be resolved. The form the kernel sandbox's rules take
  (`Sandbox.OsSandbox`): the kernel compares case-insensitively, but only on the
  resolved path, so an unresolved one must refuse rather than fall back.
  """
  @spec resolve_links(String.t()) :: {:ok, String.t()} | {:error, term()}
  def resolve_links(path) when is_binary(path) do
    path |> expand_path("/") |> resolve_components(64, &keep_case/2)
  end

  @doc """
  Every one of `paths` as `resolve_links/1` gives it, or the reason of the first
  that could not be resolved. A folder on the way to several of them is looked
  at once.
  """
  @spec resolve_all([String.t()]) :: {:ok, [String.t()]} | {:error, term()}
  def resolve_all(paths) when is_list(paths) do
    resolved = resolve_each(paths)

    case Enum.find(resolved, &match?({:error, _reason}, &1)) do
      nil -> {:ok, Enum.map(resolved, &elem(&1, 1))}
      {:error, reason} -> {:error, reason}
    end
  end

  defp resolve_each(paths) do
    {resolved, _seen} =
      paths
      |> Enum.map(&expand_path(&1, "/"))
      |> Enum.map_reduce(%{"/" => {:ok, "/"}}, &resolve_under/2)

    resolved
  end

  # A path resolves to what its folder resolves to and its own name there, up
  # to "/", which `seen` starts with.
  defp resolve_under(path, seen) when is_map_key(seen, path), do: {seen[path], seen}

  defp resolve_under(path, seen) do
    {folder, seen} = resolve_under(Path.dirname(path), seen)

    resolved =
      with {:ok, dir} <- folder,
           do: resolve_parts(dir, [Path.basename(path)], 64, &keep_case/2)

    {resolved, Map.put(seen, path, resolved)}
  end

  # A protected root needs its symlinks resolved but not its on-disk casing:
  # `protected?/2` compares on the case fold, and `real_case/2` lists every
  # directory on the way, for every root, on every sandbox decision.
  defp link_resolved_path(path), do: resolved_or_expanded(resolve_links(path), path)

  defp resolved_or_expanded({:ok, resolved}, _path), do: resolved
  defp resolved_or_expanded({:error, _reason}, path), do: Path.expand(path)

  defp resolve(path, base) do
    path
    |> expand_path(base)
    |> resolve_components(64, &real_case/2)
  end

  defp expand_path("~", _base), do: tilde_home()
  defp expand_path("~/" <> rest, _base), do: Path.join(tilde_home(), rest)
  defp expand_path("/" <> _rest = path, _base), do: Path.expand(path)
  defp expand_path(path, base), do: Path.expand(path, base)

  defp resolve_components(path, 0, _name), do: {:error, {:too_many_symlinks, path}}

  defp resolve_components(path, hops_left, name) do
    parts = Path.expand(path) |> Path.split()
    resolve_parts("/", Enum.drop(parts, 1), hops_left, name)
  end

  defp resolve_parts(current, [], _hops_left, _name), do: {:ok, current}

  defp resolve_parts(current, [part | rest], hops_left, name) do
    next = join_part(current, name.(current, part))

    case lstat(next) do
      {:ok, %{type: :symlink}} -> resolve_symlink(next, rest, hops_left, name)
      {:ok, _stat} -> resolve_parts(next, rest, hops_left, name)
      {:error, :enoent} -> {:ok, append_parts(next, rest)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp resolve_symlink(path, rest, hops_left, name) do
    with {:ok, target} <- File.read_link(path) do
      target
      |> symlink_target(Path.dirname(path))
      |> append_parts(rest)
      |> resolve_components(hops_left - 1, name)
    end
  end

  defp symlink_target("/" <> _rest = target, _parent), do: target
  defp symlink_target(target, parent), do: Path.expand(target, parent)

  defp append_parts(path, parts), do: Enum.reduce(parts, path, &Path.join(&2, &1))
  defp join_part("/", part), do: "/" <> part
  defp join_part(path, part), do: Path.join(path, part)

  # On case-insensitive filesystems (macOS APFS/HFS+) `File.lstat` succeeds for a
  # case-variant of a real entry, but the resolved string would keep the caller's
  # casing — letting `~/.SSH` slip past the case-sensitive protected-path check
  # while still landing on the real `~/.ssh` inode. Fold each existing component
  # to its true on-disk name so the path we check is the path we touch. An exact
  # match always wins, so genuinely distinct names on a case-sensitive FS are
  # left untouched.
  defp real_case(dir, part) do
    case list_dir(dir) do
      {:ok, entries} -> pick_case(entries, part)
      {:error, _reason} -> part
    end
  end

  defp keep_case(_dir, part), do: part

  # The same calls `File.lstat/1` and `File.ls/1` make, run in this process.
  # Those two queue every caller in the VM behind its one file server
  # (`:file_server_2`), which runs each call to its end, so a decision's
  # listings (every ancestor of the path, beside a temp folder of tens of
  # thousands of entries) held every other file call in the VM, and a
  # command's sandbox resolves about a hundred paths. `:prim_file.list_dir/1`
  # is what that server runs for `File.ls/1`.
  defp lstat(path) do
    case :file.read_link_info(path, [:raw, {:time, :posix}]) do
      {:ok, info} -> {:ok, File.Stat.from_record(info)}
      {:error, _reason} = error -> error
    end
  end

  defp list_dir(dir) do
    case :prim_file.list_dir(dir) do
      {:ok, names} -> {:ok, Enum.map(names, &IO.chardata_to_string/1)}
      {:error, _reason} = error -> error
    end
  end

  defp pick_case(entries, part) do
    if part in entries do
      part
    else
      folded = fold(part)
      Enum.find(entries, part, &(fold(&1) == folded))
    end
  end

  # Full Unicode case fold of the NFC form: the equivalence a case-insensitive
  # APFS or HFS+ volume matches names by (long s and `s`, sharp s and `ss`, the
  # fi ligature and `fi`), which `String.downcase/1` does not apply. ASCII, the
  # usual case, has no other normal form and folds to its ASCII lowercase, so it
  # skips the Unicode tables: a search checks every candidate file against every
  # protected root. A name that is not valid UTF-8 has no fold, and no such
  # volume can hold one, so it stays its bytes.
  defp fold(text) do
    if ascii?(text), do: String.downcase(text, :ascii), else: unicode_fold(text)
  end

  defp unicode_fold(text) do
    case :unicode.characters_to_nfc_binary(text) do
      normalized when is_binary(normalized) -> :string.casefold(normalized)
      _not_utf8 -> text
    end
  end

  defp ascii?(<<byte, rest::binary>>) when byte < 128, do: ascii?(rest)
  defp ascii?(rest), do: rest == <<>>

  defp covers?(path, root) do
    path == root or Enum.any?(["/", ".", "-"], &String.starts_with?(path, root <> &1))
  end

  # Operator-named directories: folded like the protected check, but without its
  # sibling rule, since a blocked root names exactly one directory.
  defp blocked_path?(path, blocked_roots) do
    folded = fold(path)
    Enum.any?(blocked_roots, &inside_or_equal?(folded, fold(&1)))
  end

  defp inside_any?(path, roots) do
    Enum.any?(roots, &inside_or_equal?(path, &1))
  end

  defp under_effective_root?(path, config) do
    config
    |> Mode.effective_roots()
    |> Enum.any?(&inside_or_equal?(path, &1))
  end

  defp inside_or_equal?(path, root), do: path == root or String.starts_with?(path, root <> "/")

  # Claude Code keeps its OAuth token in `<config dir>/.credentials.json` and its
  # global state (project trust flags, user MCP servers) in `~/.claude.json`, or
  # in `<config dir>/.claude.json` once `CLAUDE_CONFIG_DIR` relocates the store.
  # Only those files: the rest of `~/.claude` is skills, commands and settings an
  # owner asks the agent to edit. A relocated `CODEX_HOME` is protected whole,
  # like `~/.codex`. Both resolve through `Harness.Identity`, the same resolver a
  # coding run uses, so the floor guards the store a run actually reads.
  defp vendor_credential_paths(os_home) do
    claude_dirs = [
      Path.join(os_home, ".claude") | List.wrap(Identity.vendor_config_dir("claude"))
    ]

    claude_files =
      for dir <- claude_dirs, file <- [".credentials.json", ".claude.json"] do
        Path.join(dir, file)
      end

    [Path.join(os_home, ".claude.json") | claude_files] ++
      List.wrap(Identity.vendor_config_dir("codex"))
  end
end
