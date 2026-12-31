defmodule FermixCore.Coding.Executor.Changes do
  @moduledoc """
  A session folder's changed files against HEAD (`coding_changed_files`)
  and its Git state (a row's `git`), read on the computer that runs the
  session as `Checkout.changed/2` compares a file: its raw working bytes
  against the committed blob.

  Only Git's plumbing runs, through `Checkout.git/3`: `ls-tree` for the
  committed blobs, `ls-files` for the index and for the untracked files
  Git's ignore rules leave. A working file's blob ID is hashed here from its
  raw bytes, as `git hash-object --no-filters` hashes them, so none of the
  checkout's filters, diff drivers, hooks or fsmonitor ever runs. Only a
  file `Files` would show is listed: no dot name, secret, excluded folder,
  link or file outside the session's folder, nor one beyond a link. A
  rename is a deleted file whose exact bytes are back under another name.

  Each read runs in the task's `ChangeReader`, one at a time, within its
  deadline: at a turn's end, on `coding_open` and for every page of the
  list. It looks at each folder once, takes a file's blob ID from the last
  read while its stamp is unchanged and settled, and keeps the Git state in
  the store (`{:git, ...}`), whose rows only read it; a changed one tells
  the owner's apps their list changed.

  A session whose harness does not work in its folder (`Files.worked_in/1`) has
  none of the folder's changes, and of its Git state only the hosted
  repository the folder is of.
  """
  require Logger
  alias FermixCoding.FileName
  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.ChangeReader
  alias FermixCore.Coding.Executor.Checkout
  alias FermixCore.Coding.Executor.Files
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Origin
  alias FermixCore.Coding.Executor.Reference
  alias FermixCore.Harness.MachineStore
  alias FermixCore.RawFile
  alias FermixCore.Sandbox.PathPolicy

  # Past `files` listed or `bytes` hashed a list is `directory_too_large`. A
  # page counts lines for the whole list when it has at most `counted`
  # files, otherwise for its own files, until `counted_bytes` are compared;
  # the total's lines are known once every listed file was counted.
  @caps %{files: 10_000, bytes: 268_435_456, counted: 100, counted_bytes: 33_554_432}
  # Fifty of the longest names and handles fit a Code line.
  @page 50
  @chunk 1_048_576
  # Folders `Files` never lists, which Git need not walk for untracked files.
  @excluded ~w(node_modules _build .*)

  @type entry :: %{
          name: String.t(),
          change: String.t(),
          from: String.t() | nil,
          oid: String.t() | nil,
          work: String.t() | :moving | nil,
          path: String.t() | nil,
          stat: File.Stat.t() | nil
        }

  @doc """
  One page of the task's changed files from `req`'s `cursor`, each with its
  handle for `coding_preview` and its lines, and the list's total.
  """
  @spec page(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def page(s, task, req) when is_map(s) and is_map(task) and is_map(req) do
    opts = Keyword.put(s.opts, :deadline, ChangeReader.deadline(s.opts))

    with {:ok, ctx} <- Reference.context(s, task),
         {:ok, list, kept} <- ChangeReader.list(s, task),
         digest = fingerprint(list),
         {:ok, index} <- offset(ctx, digest, req["cursor"]),
         {:ok, counts, fresh} <- counts(task, counted(list, index, opts), kept, opts) do
      :ok = ChangeReader.counted(s, task, fresh)

      files =
        for entry <- Enum.slice(list, index, @page),
            do: item(ctx, entry, Map.get(counts, entry.name))

      next = index + length(files)
      cursor = if next < length(list), do: Reference.issue(ctx, %{changes: digest, index: next})
      {:ok, %{files: files, total: total(list, counts), next_cursor: cursor}}
    end
  end

  @doc """
  One read of the task's folder for its `ChangeReader`: its changed files
  from `hashes`, the blob IDs the last read kept, and the blob IDs to keep
  for the next. The folder's Git state is kept in the store with it. A
  folder the owner has not approved is not read.
  """
  @spec read(map(), map(), map(), keyword()) ::
          {{:ok, [entry()]} | {:error, term()}, map()}
  def read(s, task, hashes, opts)
      when is_map(s) and is_map(task) and is_map(hashes) and is_list(opts) do
    opts = Files.resolved(opts)

    case catalog(s, {:folder, s, task.folder_id}) do
      {:ok, %{approved: true}} ->
        {listed, hashes} = list(task, opts, hashes)
        _kept = keep(s, task, known(task, listed, opts))
        {listed, hashes}

      {:ok, _not_approved} ->
        {{:error, :access_required}, hashes}

      {:error, reason} ->
        _unread = unread(reason)
        {{:error, reason}, hashes}
    end
  end

  @doc """
  The changed files under the task's folder, each named from it, in
  Finder's order (`Files.order/1`), and the blob IDs to keep for the next
  read. A folder outside Git, or a repository with no commit, is
  `no_commit`; past `opts[:deadline]`, `executor_timeout`; and a session whose
  harness does not work in its folder, `unsupported_operation`.
  """
  @spec list(map(), keyword(), map()) :: {{:ok, [entry()]} | {:error, term()}, map()}
  def list(t, opts, hashes \\ %{}) when is_map(t) and is_list(opts) and is_map(hashes) do
    prefix = if t.cwd == t.root, do: "", else: Path.relative_to(t.cwd, t.root)
    caps = caps(opts)

    with :ok <- Files.worked_in(t),
         {:ok, base} <- Checkout.head(t.root, opts),
         {:ok, tree} <- listing(t.root, ["ls-tree", "-r", "-z", base], prefix, opts),
         {:ok, index} <- listing(t.root, ~w(ls-files --cached -t -z), prefix, opts),
         {:ok, others} <- listing(t.root, others(), prefix, opts),
         {committed, tracked} = committed(tree, prefix),
         {staged, sparse} = indexed(index, prefix),
         new = fresh(tracked, staged, untracked(others, prefix)),
         :ok <- within(map_size(committed) + length(new), caps.files),
         pass = pass(t, opts, hashes, algo(base), caps.bytes),
         {:ok, old, pass} <- compared(pass, committed, sparse),
         {:ok, found, pass} <- found(pass, new),
         old = aliased(pass, committed, old, found),
         {:ok, entries, pass} <- renamed(pass, old, found) do
      {{:ok, ordered(entries)}, pass.kept}
    else
      {:error, reason, pass} -> {{:error, reason}, kept(hashes, pass.kept)}
      {:error, reason} -> {{:error, reason}, hashes}
    end
  end

  @doc """
  The task folder's Git state as a row shows it: its `branch` (nil when
  HEAD is detached), HEAD's short `commit` (nil before the first), how many
  files `list/3` names as `changed` (nil before the first commit or past
  its limits), the linked `worktree`'s name (nil in the main one) and, where
  it is of one, the hosted `repository` (`Origin.project/2`); nil for a folder
  outside Git.
  """
  @spec state(map(), keyword()) :: {:ok, map() | nil} | {:error, term()}
  def state(t, opts) when is_map(t) and is_list(opts) do
    opts = Files.resolved(opts)
    {listed, _hashes} = list(t, opts)
    known(t, listed, opts)
  end

  @doc """
  Ask the task's `ChangeReader` to read its folder and keep its Git state,
  without waiting for it: `:unread` when it could not be asked, which the
  log names.
  """
  @spec refresh(map(), map()) :: :ok | :unread
  def refresh(s, task) when is_map(s) and is_map(task) do
    case ChangeReader.refresh(s, task) do
      :ok -> :ok
      {:error, reason} -> unread(reason)
    end
  end

  @doc "The most files a list compares."
  @spec file_limit() :: pos_integer()
  def file_limit, do: @caps.files

  defp known(t, listed, opts) do
    with :git <- repository(t.root),
         {:ok, stands} <- stands(t, listed, opts),
         {:ok, project} <- Origin.project(t.root, opts) do
      {:ok, of_project(stands, project)}
    else
      :outside -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  # How the folder stands is another's work to a session whose harness does not work there.
  defp stands(_t, {:error, :unsupported_operation}, _opts), do: {:ok, nil}

  defp stands(t, listed, opts) do
    with {:ok, changed} <- changed(listed),
         {:ok, branch} <- branch(t, opts),
         {:ok, commit} <- commit(t.root, opts),
         {:ok, worktree} <- worktree(t.root, opts),
         do: {:ok, %{branch: branch, commit: commit, changed: changed, worktree: worktree}}
  end

  defp of_project(stands, nil), do: stands

  defp of_project(nil, project),
    do: of_project(%{branch: nil, commit: nil, changed: nil, worktree: nil}, project)

  defp of_project(stands, project), do: Map.put(stands, :repository, project)

  defp repository(root) do
    case RawFile.lstat(Path.join(root, ".git")) do
      {:ok, _} -> :git
      {:error, :enoent} -> :outside
      {:error, reason} -> {:error, Folders.read_fault(reason)}
    end
  end

  # A list that failed, such as on a file the computer may not read, leaves
  # the count unknown; the rest of the state is read on its own.
  defp changed({:ok, list}), do: {:ok, length(list)}
  defp changed({:error, _why}), do: {:ok, nil}

  @doc """
  The branch checked out in the folder of the session `t`, nil on none, and
  `unsupported_operation` where its harness does not work there. `symbolic-ref`
  names the branch HEAD is on, born or not; a detached HEAD is its exit 1.
  """
  @spec branch(map(), keyword()) :: {:ok, String.t() | nil} | {:error, term()}
  def branch(%{root: root} = t, opts) when is_binary(root) and is_list(opts) do
    with :ok <- Files.worked_in(t),
         {:ok, out} <- Checkout.run_git(root, ~w(symbolic-ref --quiet --short HEAD), opts) do
      {:ok, shown(String.trim_trailing(out, "\n"))}
    else
      {:error, {:exit, 1}} -> {:ok, nil}
      {:error, {:exit, _}} -> {:error, :invalid_git_directory}
      {:error, reason} -> {:error, reason}
    end
  end

  defp commit(root, opts) do
    with {:ok, oid} <- Checkout.head(root, opts),
         {:ok, out} <- Checkout.git(root, ["rev-parse", "--short", oid], opts),
         short = String.trim(out),
         true <- Regex.match?(~r/\A[0-9a-f]{4,64}\z/, short) do
      {:ok, short}
    else
      {:error, :no_commit} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
      false -> {:error, :invalid_git_directory}
    end
  end

  # A linked worktree's Git directory is `worktrees/<id>` in the shared one;
  # it is named as `coding_grant` names it, by its folder.
  defp worktree(root, opts) do
    with {:ok, out} <- Checkout.git(root, ~w(rev-parse --git-dir --git-common-dir), opts) do
      case Enum.map(String.split(out, "\n", trim: true), &Path.expand(&1, root)) do
        [dir, common] when dir != common ->
          {:ok,
           if(Path.dirname(dir) == Path.join(common, "worktrees"), do: shown(Path.basename(root)))}

        [_dir, _common] ->
          {:ok, nil}

        _other ->
          {:error, :invalid_git_directory}
      end
    end
  end

  # A name a row can carry: text, no control character, at most 255 bytes.
  defp shown(name) do
    name = String.replace_invalid(name)
    if byte_size(name) in 1..255 and not Regex.match?(~r/[\x00-\x1F\x7F]/, name), do: name
  end

  defp keep(s, task, {:ok, git}) do
    case catalog(s, {:git, s, task.task_id, git}) do
      {:ok, :changed} ->
        :ok = Activity.announce(s, {:coding_index, s.executor_id})
        :changed

      {:ok, :same} ->
        :same

      {:error, reason} ->
        unread(reason)
    end
  end

  defp keep(_s, _task, {:error, reason}), do: unread(reason)

  defp catalog(s, op), do: MachineStore.operation({:catalog, op}, server: s.store)

  defp unread(reason) do
    Logger.warning("Code could not read or keep a session folder's Git state: #{inspect(reason)}")
    :unread
  end

  @doc """
  Whether a file listed as deleted still is: `:current` while nothing Code
  may open is at `rel`, `:changed` once something is, or the fault that kept
  the computer from looking.
  """
  @spec still_deleted(map(), map(), String.t()) :: :current | :changed | {:error, term()}
  def still_deleted(s, t, rel) when is_map(s) and is_map(t) and is_binary(rel) do
    pass = pass(t, Files.resolved(s.opts), %{}, :sha, 0)

    with :ok <- Files.worked_in(t) do
      case working(pass, rel) do
        {:gone, _pass} -> :current
        {{:error, reason}, _pass} -> {:error, reason}
        {_present, _pass} -> :changed
      end
    end
  end

  defp caps(opts), do: Map.merge(@caps, Keyword.get(opts, :change_caps, %{}))

  defp algo(base), do: if(byte_size(base) == 64, do: :sha256, else: :sha)

  defp others, do: ~w(ls-files --others --exclude-standard -z) ++ excluded()
  defp excluded, do: Enum.flat_map(@excluded, &["-x", &1])

  # A listing larger than Git's output limit is a folder too large to list.
  defp listing(root, args, prefix, opts) do
    paths = if prefix == "", do: [], else: ["--", prefix]

    case Checkout.git(root, args ++ paths, opts) do
      {:error, :file_too_large} -> {:error, :directory_too_large}
      result -> result
    end
  end

  defp within(n, cap) when n <= cap, do: :ok
  defp within(_n, _cap), do: {:error, :directory_too_large}

  # Git names a path from the checkout's root; a page names it from the
  # session's folder. A JSON-escaped name past 1,024 bytes would not fit
  # its handle, so it is never listed.
  defp local(path, ""), do: listable(path)

  defp local(path, prefix) do
    size = byte_size(prefix) + 1

    if String.starts_with?(path, prefix <> "/"),
      do: listable(binary_part(path, size, byte_size(path) - size))
  end

  defp listable(name) do
    if FileName.visible?(name) and byte_size(Jason.encode!(name)) <= 1026, do: name
  end

  # Only plain files are compared: a link or a submodule never is, and a
  # name HEAD has as either is no new file (`tracked`) either.
  defp committed(tree, prefix) do
    entries =
      for entry <- String.split(tree, <<0>>, trim: true),
          [meta, path] <- [:binary.split(entry, "\t")],
          [mode, _type, oid] <- [String.split(meta)],
          name = local(path, prefix),
          name != nil,
          do: {name, mode, oid}

    blobs =
      for {name, mode, oid} <- entries, mode in ~w(100644 100755), into: %{}, do: {name, oid}

    {blobs, MapSet.new(entries, &elem(&1, 0))}
  end

  # The index's files, and those of them a sparse checkout leaves out of the
  # folder (`S`), which are not deleted.
  defp indexed(data, prefix) do
    tagged =
      for <<tag, " ", path::binary>> <- String.split(data, <<0>>, trim: true),
          name = local(path, prefix),
          name != nil,
          do: {tag, name}

    {for({_, name} <- tagged, uniq: true, do: name), MapSet.new(for {?S, n} <- tagged, do: n)}
  end

  # A nested repository is listed as its folder, ending in `/`.
  defp untracked(data, prefix) do
    for path <- String.split(data, <<0>>, trim: true),
        not String.ends_with?(path, "/"),
        name = local(path, prefix),
        name != nil,
        do: name
  end

  defp fresh(tracked, staged, untracked) do
    added = for name <- staged, not MapSet.member?(tracked, name), do: {name, "added"}
    others = for name <- untracked, not MapSet.member?(tracked, name), do: {name, "untracked"}
    added ++ others
  end

  # One read's state: the folders it has looked at, the committed names
  # found as files by device and inode (`files`), the blob IDs it may take
  # from the last read (`cached`) and those it keeps for the next (`kept`),
  # the bytes it may still hash and when it must end.
  defp pass(t, opts, hashes, algo, bytes) do
    %{
      t: t,
      roots: [opts[:home] | opts[:protected]],
      algo: algo,
      left: bytes,
      dirs: %{},
      files: %{},
      cached: hashes,
      kept: %{},
      settled: now_s(opts) - Files.racy_s(),
      deadline: opts[:deadline],
      hashing: opts[:hashing]
    }
  end

  # A read the deadline cut short keeps what it hashed beside what the last
  # one kept, within the file limit.
  defp kept(hashes, new) do
    all = Map.merge(hashes, new)
    if map_size(all) > @caps.files, do: new, else: all
  end

  defp now_s(opts) do
    case opts[:now_s] do
      now when is_function(now, 0) -> now.()
      nil -> System.os_time(:second)
    end
  end

  defp in_time(nil), do: :ok

  defp in_time(deadline) when is_integer(deadline) do
    if System.monotonic_time(:millisecond) < deadline,
      do: :ok,
      else: {:error, :executor_timeout}
  end

  # Each committed file the folder has with other bytes is modified, and one
  # it no longer has is deleted.
  defp compared(pass, committed, sparse) do
    Enum.reduce_while(committed, {:ok, [], pass}, fn {name, oid}, {:ok, acc, pass} ->
      case compare(pass, name, oid) do
        {:same, pass} -> {:cont, {:ok, acc, pass}}
        {:gone, pass} -> {:cont, {:ok, deleted(acc, name, oid, sparse), pass}}
        {%{} = entry, pass} -> {:cont, {:ok, [entry | acc], pass}}
        {:error, reason, pass} -> {:halt, {:error, reason, pass}}
      end
    end)
  end

  defp deleted(acc, name, oid, sparse) do
    if MapSet.member?(sparse, name),
      do: acc,
      else: [entry(name, "deleted", oid, nil, nil) | acc]
  end

  defp entry(name, change, oid, path, stat),
    do: %{name: name, change: change, from: nil, oid: oid, work: nil, path: path, stat: stat}

  defp compare(pass, name, oid) do
    with :ok <- in_time(pass.deadline),
         {{:file, path, stat}, pass} <- working(pass, name),
         pass = %{pass | files: Map.put(pass.files, inode(stat), name)},
         {:ok, work, pass} <- hashed(pass, name, path, stat) do
      if work == oid,
        do: {:same, pass},
        else: {%{entry(name, "modified", oid, path, stat) | work: work}, pass}
    else
      {:error, reason} -> {:error, reason, pass}
      {:hidden, pass} -> {:same, pass}
      {{:error, reason}, pass} -> {:error, reason, pass}
      other -> other
    end
  end

  # What is at `name`, as `Files.locate/3` would find it: a file Code may
  # open, nothing (or a folder, or a path beyond a link), an entry Code
  # never opens (a link, a protected path, a file with other names), or a
  # fault. Each folder on the way is looked at once a read.
  defp working(pass, name) do
    path = Path.join(pass.t.cwd, name)

    case folder(pass, Path.dirname(path)) do
      {:plain, pass} -> {leaf(pass, path), pass}
      {:beyond, pass} -> {:gone, pass}
      {{:error, reason}, pass} -> {{:error, reason}, pass}
    end
  end

  defp leaf(pass, path) do
    case lstat(path) do
      {:ok, stat} ->
        if PathPolicy.protected?(path, pass.roots), do: :hidden, else: kind(path, stat)

      {:error, reason} when reason in [:enoent, :enotdir] ->
        :gone

      {:error, reason} ->
        {:error, Folders.read_fault(reason)}
    end
  end

  defp kind(path, %{type: :regular, links: 1} = stat), do: {:file, path, stat}
  defp kind(_path, %{type: :directory}), do: :gone
  defp kind(_path, _other), do: :hidden

  # A folder Code may look in (`:plain`), or one at or beyond a link or
  # gone (`:beyond`), looked at once a read. The session's folder is
  # resolved whole once; each folder below it is one `lstat`, so the walk is
  # as deep as the name, at most 512 levels.
  defp folder(%{dirs: dirs} = pass, dir) when is_map_key(dirs, dir),
    do: {Map.fetch!(dirs, dir), pass}

  defp folder(pass, dir) do
    {verdict, pass} = if dir == pass.t.cwd, do: {top(dir), pass}, else: below(pass, dir)
    {verdict, %{pass | dirs: Map.put(pass.dirs, dir, verdict)}}
  end

  defp top(dir) do
    case PathPolicy.resolve_links(dir) do
      {:ok, ^dir} -> :plain
      {:ok, _elsewhere} -> :beyond
      {:error, reason} when reason in [:enoent, :enotdir] -> :beyond
      {:error, reason} when is_atom(reason) -> {:error, Folders.read_fault(reason)}
      {:error, _too_many_links} -> :beyond
    end
  end

  defp below(pass, dir) do
    case folder(pass, Path.dirname(dir)) do
      {:plain, pass} -> {inner(dir), pass}
      other -> other
    end
  end

  defp inner(dir) do
    case lstat(dir) do
      {:ok, %{type: :directory}} -> :plain
      {:ok, _link_or_file} -> :beyond
      {:error, reason} when reason in [:enoent, :enotdir] -> :beyond
      {:error, reason} -> {:error, Folders.read_fault(reason)}
    end
  end

  # In this process, not the VM's one file server, with the times a stamp
  # compares.
  defp lstat(path) do
    with {:ok, info} <- :file.read_link_info(path, [:raw, {:time, :posix}]),
         do: {:ok, File.Stat.from_record(info)}
  end

  defp found(pass, new) do
    Enum.reduce_while(new, {:ok, [], pass}, fn {name, change}, {:ok, acc, pass} ->
      with :ok <- in_time(pass.deadline),
           {{:file, path, stat}, pass} <- working(pass, name) do
        {:cont, {:ok, [entry(name, change, nil, path, stat) | acc], pass}}
      else
        {:error, reason} -> {:halt, {:error, reason, pass}}
        {{:error, reason}, pass} -> {:halt, {:error, reason, pass}}
        {_absent, pass} -> {:cont, {:ok, acc, pass}}
      end
    end)
  end

  # On a folder that ignores case or Unicode form, a committed name can open
  # a new name's file, the same device and inode: that committed name is
  # gone, and a rename pairs it as any other.
  defp aliased(pass, committed, old, found) do
    gone =
      for entry <- found,
          was = Map.get(pass.files, inode(entry.stat)),
          was not in [nil, entry.name],
          uniq: true,
          do: was

    kept = Enum.reject(old, &(&1.name in gone))
    kept ++ for(name <- gone, do: entry(name, "deleted", Map.fetch!(committed, name), nil, nil))
  end

  defp inode(stat), do: {stat.major_device, stat.inode}

  # A deleted file whose exact bytes are a new file's was renamed to it,
  # each paired once, by name. An empty file is no rename.
  defp renamed(pass, entries, found) do
    gone = entries |> Enum.filter(&(&1.change == "deleted")) |> Enum.sort_by(& &1.name)

    if gone == [] do
      {:ok, entries ++ found, pass}
    else
      with {:ok, hashed, pass} <- hash_new(pass, Enum.sort_by(found, & &1.name)) do
        {pairs, rest} = pair(hashed, Enum.group_by(gone, & &1.oid))
        kept = Enum.reject(entries, &(&1.change == "deleted" and &1.name in pairs.from))
        {:ok, kept ++ pairs.renamed ++ rest, pass}
      end
    end
  end

  defp hash_new(pass, found) do
    Enum.reduce_while(found, {:ok, [], pass}, fn entry, {:ok, acc, pass} ->
      case candidate(pass, entry) do
        {:ok, oid, pass} -> {:cont, {:ok, [{entry, oid} | acc], pass}}
        {:gone, pass} -> {:cont, {:ok, acc, pass}}
        {:error, reason, pass} -> {:halt, {:error, reason, pass}}
      end
    end)
    |> case do
      {:ok, acc, pass} -> {:ok, Enum.reverse(acc), pass}
      {:error, reason, pass} -> {:error, reason, pass}
    end
  end

  # A new file is new whatever it holds, so one the read may no longer hash
  # (past its bytes) or may not read is listed, as no rename (nil).
  defp candidate(pass, entry) do
    case hashed(pass, entry.name, entry.path, entry.stat) do
      {:ok, oid, pass} when is_binary(oid) and entry.stat.size > 0 ->
        {:ok, oid, pass}

      {:ok, _empty_or_moving, pass} ->
        {:ok, nil, pass}

      {:error, why, pass} when why in [:directory_too_large, :folder_unreadable] ->
        {:ok, nil, pass}

      other ->
        other
    end
  end

  defp pair(hashed, gone) do
    {pairs, rest, _gone} =
      Enum.reduce(hashed, {%{renamed: [], from: []}, [], gone}, fn {entry, oid}, {p, rest, g} ->
        case Map.get(g, oid, []) do
          [old | others] when oid != nil ->
            moved = %{entry | change: "renamed", from: old.name, oid: oid, work: oid}

            {%{renamed: [moved | p.renamed], from: [old.name | p.from]}, rest,
             %{g | oid => others}}

          _none ->
            {p, [entry | rest], g}
        end
      end)

    {pairs, rest}
  end

  defp ordered(entries) do
    by = Map.new(entries, &{&1.name, &1})
    entries |> Enum.map(& &1.name) |> Files.order() |> Enum.map(&Map.fetch!(by, &1))
  end

  # The file's blob ID: the last read's while its stamp is the same,
  # otherwise hashed from its bytes, within the bytes a list may hash.
  defp hashed(pass, name, path, stat) do
    stamp = Files.stamp(stat)
    algo = pass.algo

    case pass.cached do
      %{^name => {^stamp, ^algo, oid}} -> {:ok, oid, remember(pass, name, stamp, oid)}
      _unknown -> digest_file(pass, name, path, stat)
    end
  end

  defp digest_file(%{left: left} = pass, _name, _path, %{size: size}) when size > left,
    do: {:error, :directory_too_large, pass}

  defp digest_file(pass, name, path, stat) do
    :ok = if pass.hashing, do: pass.hashing.(path), else: :ok
    pass = %{pass | left: pass.left - stat.size}

    case blob_id(path, stat, pass.algo) do
      {:ok, :moving} -> {:ok, :moving, pass}
      {:ok, oid} -> {:ok, oid, settled(pass, name, stat, oid)}
      :gone -> {:gone, pass}
      {:error, reason} -> {:error, reason, pass}
    end
  end

  defp settled(pass, name, stat, oid) do
    if stat.mtime < pass.settled and stat.ctime < pass.settled,
      do: remember(pass, name, Files.stamp(stat), oid),
      else: pass
  end

  defp remember(pass, name, stamp, oid),
    do: %{pass | kept: Map.put(pass.kept, name, {stamp, pass.algo, oid})}

  # Git's blob ID of these raw bytes (`hash-object --no-filters`), read
  # through one descriptor while the file stays the one located. A file
  # whose bytes moved while it was read is changing, so it differs.
  defp blob_id(path, stat, algo) do
    case :file.open(path, [:binary, :raw, :read]) do
      {:ok, fd} ->
        try do
          digest(fd, path, stat, algo)
        after
          :ok = :file.close(fd)
        end

      {:error, reason} when reason in [:enoent, :enotdir] ->
        :gone

      {:error, reason} ->
        {:error, Folders.read_fault(reason)}
    end
  end

  defp digest(fd, path, stat, algo) do
    header = :crypto.hash_update(:crypto.hash_init(algo), "blob #{stat.size}\0")

    with {:ok, state} <- feed(fd, header, stat.size, div(stat.size, @chunk) + 1),
         true <- same?(:file.read_file_info(fd, time: :posix), stat),
         true <- same?(:file.read_link_info(path, [:raw, {:time, :posix}]), stat) do
      {:ok, Base.encode16(:crypto.hash_final(state), case: :lower)}
    else
      false -> {:ok, :moving}
      :moving -> {:ok, :moving}
      {:error, reason} -> {:error, Folders.read_fault(reason)}
    end
  end

  defp same?({:ok, record}, stat),
    do: Files.stamp(File.Stat.from_record(record)) == Files.stamp(stat)

  defp same?({:error, _}, _stat), do: false

  defp feed(_fd, state, 0, _reads), do: {:ok, state}
  defp feed(_fd, _state, _left, 0), do: :moving

  defp feed(fd, state, left, reads) do
    case :file.read(fd, min(left, @chunk)) do
      {:ok, data} -> feed(fd, :crypto.hash_update(state, data), left - byte_size(data), reads - 1)
      :eof -> :moving
      {:error, reason} -> {:error, reason}
    end
  end

  defp fingerprint(list),
    do: Files.sha256(:erlang.term_to_binary(for e <- list, do: {e.name, e.change, e.from}))

  defp offset(_ctx, _digest, nil), do: {:ok, 0}

  defp offset(ctx, digest, id) do
    case Reference.open(ctx, id) do
      {:ok, %{"changes" => ^digest, "index" => n}} when is_integer(n) and n >= 0 -> {:ok, n}
      _ -> {:error, :stale_page}
    end
  end

  defp counted(list, index, opts) do
    if length(list) <= caps(opts).counted, do: list, else: Enum.slice(list, index, @page)
  end

  # Lines added and removed, file by file, until `counted_bytes` have been
  # compared or the deadline passed; a file past either has none. Counts
  # are kept by what they compare (`count_key/2`), so later pages take them
  # as they are (`kept`); the new ones are `fresh`.
  defp counts(t, entries, kept, opts) do
    start = {:ok, %{}, %{}, caps(opts).counted_bytes}
    settled = now_s(opts) - Files.racy_s()

    result =
      Enum.reduce_while(entries, start, fn entry, {:ok, acc, fresh, left} ->
        key = count_key(entry, settled)
        tally(count(t, entry, cached(kept, key), left, opts), entry.name, key, {acc, fresh, left})
      end)

    with {:ok, acc, fresh, _left} <- result, do: {:ok, acc, fresh}
  end

  defp cached(_kept, nil), do: :error
  defp cached(kept, key), do: Map.fetch(kept, key)

  defp count(t, entry, kept, left, opts) do
    cond do
      match?({:ok, _}, kept) -> {:known, elem(kept, 1)}
      left <= 0 or in_time(opts[:deadline]) != :ok -> :stop
      true -> read_lines(t, entry, opts)
    end
  end

  defp tally({:known, n}, name, _key, {acc, fresh, left}),
    do: {:cont, {:ok, Map.put(acc, name, n), fresh, left}}

  defp tally({:read, n, used}, name, key, {acc, fresh, left}),
    do: {:cont, {:ok, Map.put(acc, name, n), keyed(fresh, key, n), left - used}}

  defp tally(:stop, _name, _key, {acc, fresh, left}), do: {:halt, {:ok, acc, fresh, left}}
  defp tally({:error, reason}, _name, _key, _state), do: {:halt, {:error, reason}}

  # Counting stops at the page's deadline: the files left have no counts.
  # A file written since it was listed has none, and none are kept for it.
  defp read_lines(t, entry, opts) do
    case lines(t, entry, opts) do
      {:ok, n, used} -> {:read, n, used}
      {:error, :file_changed} -> {:known, nil}
      {:error, :executor_timeout} -> :stop
      {:error, reason} -> {:error, reason}
    end
  end

  # Counts are kept by what they compare: a modified or renamed file's two
  # blob IDs, a deleted file's one, and a new file's stamp once its times
  # are past the racy window (Git's rule), as its blob ID is kept.
  defp count_key(%{change: change, work: work} = e, _settled)
       when change in ~w(modified renamed) and is_binary(work),
       do: {e.name, e.oid, work}

  defp count_key(%{change: "deleted"} = e, _settled), do: {e.name, e.oid, nil}

  defp count_key(%{change: change, stat: stat} = e, settled)
       when change in ~w(added untracked) and stat.mtime < settled and stat.ctime < settled,
       do: {e.name, nil, Files.stamp(stat)}

  defp count_key(_entry, _settled), do: nil

  defp keyed(fresh, nil, _n), do: fresh
  defp keyed(fresh, key, n), do: Map.put(fresh, key, n)

  # A binary file, one past 4 MiB or one the computer may not read has no
  # counts; any other fault is the page's.
  defp lines(t, entry, opts) do
    case compared_lines(t, entry, opts) do
      {:ok, counts, used} -> {:ok, counts, used}
      {:error, reason} -> uncounted(Folders.read_fault(reason))
    end
  end

  defp uncounted(why) when why in [:file_too_large, :folder_unreadable], do: {:ok, nil, 0}
  defp uncounted(why), do: {:error, why}

  defp compared_lines(t, %{change: "deleted"} = e, opts) do
    with {:ok, old} <- Checkout.blob(t.root, e.oid, opts),
         do: {:ok, if(text?(old, e.name), do: {0, line_count(old)}), byte_size(old)}
  end

  # A rename's bytes are its committed ones: nothing added or removed.
  defp compared_lines(_t, %{change: "renamed"} = e, _opts) do
    with {:ok, new} <- Files.read(e.path, e.stat),
         do: {:ok, if(text?(new, e.name), do: {0, 0}), byte_size(new)}
  end

  defp compared_lines(t, %{change: "modified"} = e, opts) do
    with {:ok, new} <- Files.read(e.path, e.stat),
         :ok <- hashed_as(new, e),
         {:ok, old} <- Checkout.blob(t.root, e.oid, opts),
         {:ok, counts} <- text_lines(old, new, e.name, opts) do
      {:ok, counts, byte_size(old) + byte_size(new)}
    end
  end

  defp compared_lines(_t, e, _opts) do
    with {:ok, new} <- Files.read(e.path, e.stat),
         do: {:ok, if(text?(new, e.name), do: {line_count(new), 0}), byte_size(new)}
  end

  # The bytes read are the ones the list hashed, so their counts may be kept
  # by that blob ID.
  defp hashed_as(bytes, %{work: work, oid: oid}) when is_binary(work) do
    data = ["blob #{byte_size(bytes)}\0", bytes]
    hash = Base.encode16(:crypto.hash(algo(oid), data), case: :lower)
    if hash == work, do: :ok, else: {:error, :file_changed}
  end

  defp hashed_as(_bytes, _moving), do: {:error, :file_changed}

  defp text_lines(old, new, name, opts) do
    if text?(old, name) and text?(new, name),
      do: Checkout.lines(old, new, name, opts),
      else: {:ok, nil}
  end

  # The lines a unified diff adds or removes for a whole file: its line
  # feeds, and a last line without one.
  defp line_count(""), do: 0

  defp line_count(bytes) do
    feeds = bytes |> :binary.matches("\n") |> length()
    if :binary.last(bytes) == ?\n, do: feeds, else: feeds + 1
  end

  defp text?("", _name), do: true
  defp text?(bytes, name), do: Files.mime(bytes, name) == {:ok, "text/plain"}

  # The total's lines are known once every listed file was counted; a
  # binary file, or one past 4 MiB, adds none.
  defp total(list, counts) do
    known =
      if map_size(counts) == length(list), do: counts |> Map.values() |> Enum.reject(&is_nil/1)

    %{
      files: length(list),
      added: if(known, do: known |> Enum.map(&elem(&1, 0)) |> Enum.sum()),
      removed: if(known, do: known |> Enum.map(&elem(&1, 1)) |> Enum.sum())
    }
  end

  # A deleted file's handle names it and the committed blob it was; a working
  # file's is `Files`' own, with the committed blob a rename compares with.
  defp item(ctx, entry, counts) do
    {added, removed} = counts || {nil, nil}

    %{
      file_id: Reference.issue(ctx, handle(entry)),
      name: entry.name,
      change: entry.change,
      from: entry.from,
      added: added,
      removed: removed
    }
  end

  defp handle(%{change: "deleted"} = entry), do: %{deleted: entry.name, blob: entry.oid}

  defp handle(%{change: "renamed"} = entry),
    do: %{relative: entry.name, stamp: Files.stamp(entry.stat), blob: entry.oid}

  defp handle(entry), do: %{relative: entry.name, stamp: Files.stamp(entry.stat)}
end
