defmodule FermixCore.Coding.Executor.Changes do
  @moduledoc """
  A session folder's changed files against HEAD (`coding_changed_files`),
  read on the computer that runs the session as `Checkout.changed/2`
  compares a file: its raw working bytes against the committed blob.

  Only Git's plumbing runs, through `Checkout.git/3`: `ls-tree` for the
  committed blobs, `ls-files` for the index and for the untracked files
  Git's ignore rules leave. A working file's blob ID is hashed here from its
  raw bytes, as `git hash-object --no-filters` hashes them, so none of the
  checkout's filters, diff drivers, hooks or fsmonitor ever runs. Only a
  file `Files` would show is listed: no dot name, secret, excluded folder,
  link or file outside the session's folder. A rename is a deleted file
  whose exact bytes are back under another name.
  """
  alias FermixCore.Coding.Executor.Checkout
  alias FermixCore.Coding.Executor.Files
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Reference
  alias FermixCore.RawFile

  # Past `files` listed or `bytes` hashed a list is `directory_too_large`. A
  # read counts lines for the whole list when it has at most `counted`
  # files and `counted_bytes` compared; otherwise only for its page, and the
  # total's lines are unknown.
  @caps %{files: 10_000, bytes: 268_435_456, counted: 100, counted_bytes: 33_554_432}
  # Fifty files, or fewer within the budget a Code line leaves them.
  @page 50
  @budget 24_000
  @chunk 1_048_576
  # Folders `Files` never lists, which Git need not walk for untracked files.
  @excluded ~w(node_modules _build .*)

  @type entry :: %{
          name: String.t(),
          change: String.t(),
          from: String.t() | nil,
          oid: String.t() | nil,
          path: String.t() | nil,
          stat: File.Stat.t() | nil
        }

  @doc """
  One page of the task's changed files from `req`'s `cursor`, each with its
  handle for `coding_preview` and its lines, and the list's total.
  """
  @spec page(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def page(s, task, req) when is_map(s) and is_map(task) and is_map(req) do
    opts = Files.resolved(s.opts)

    with {:ok, ctx} <- Reference.context(s, task),
         {:ok, list} <- list(task, opts),
         digest = fingerprint(list),
         {:ok, index} <- offset(ctx, digest, req["cursor"]),
         {:ok, counts} <- counts(task, counted(list, index, opts), opts) do
      files = pack(ctx, Enum.slice(list, index, @page), counts)
      next = index + length(files)
      cursor = if next < length(list), do: Reference.issue(ctx, %{changes: digest, index: next})
      {:ok, %{files: files, total: total(list, counts), next_cursor: cursor}}
    end
  end

  @doc """
  The changed files under the task's folder, each named from it, in
  Finder's order (`Files.order/1`). A folder outside Git, or a repository
  with no commit, is `no_commit`.
  """
  @spec list(map(), keyword()) :: {:ok, [entry()]} | {:error, term()}
  def list(t, opts) when is_map(t) and is_list(opts) do
    prefix = if t.cwd == t.root, do: "", else: Path.relative_to(t.cwd, t.root)
    caps = caps(opts)

    with {:ok, base} <- Checkout.head(t.root, opts),
         {:ok, tree} <- listing(t.root, ["ls-tree", "-r", "-z", base], prefix, opts),
         {:ok, index} <- listing(t.root, ~w(ls-files --cached -t -z), prefix, opts),
         {:ok, others} <- listing(t.root, others(), prefix, opts),
         committed = committed(tree, prefix),
         {staged, sparse} = indexed(index, prefix),
         new = fresh(committed, staged, untracked(others, prefix)),
         :ok <- within(map_size(committed) + length(new), caps.files),
         algo = if(byte_size(base) == 64, do: :sha256, else: :sha),
         {:ok, old, left} <- compared(t, committed, sparse, {algo, caps.bytes}, opts),
         {:ok, found} <- found(t, new, opts),
         {:ok, entries} <- renamed(old, found, {algo, left}) do
      {:ok, ordered(entries)}
    end
  end

  @doc """
  Whether a file listed as deleted still is: `:current` while nothing is
  at `rel`, `:changed` once something is, or the fault that kept the
  computer from looking.
  """
  @spec still_deleted(map(), map(), String.t()) :: :current | :changed | {:error, term()}
  def still_deleted(s, t, rel) when is_map(s) and is_map(t) and is_binary(rel) do
    case working(t, rel, Files.resolved(s.opts)) do
      :gone -> :current
      {:error, reason} -> {:error, reason}
      _present -> :changed
    end
  end

  defp caps(opts), do: Map.merge(@caps, Keyword.get(opts, :change_caps, %{}))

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
    if name != "" and Enum.all?(Path.split(name), &Files.visible?/1) and
         byte_size(Jason.encode!(name)) <= 1026,
       do: name
  end

  # Only plain files are compared: a link or a submodule never is.
  defp committed(tree, prefix) do
    for entry <- String.split(tree, <<0>>, trim: true),
        [meta, path] <- [:binary.split(entry, "\t")],
        [mode, "blob", oid] when mode in ~w(100644 100755) <- [String.split(meta)],
        name = local(path, prefix),
        name != nil,
        into: %{},
        do: {name, oid}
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

  defp fresh(committed, staged, untracked) do
    added = for name <- staged, not Map.has_key?(committed, name), do: {name, "added"}
    others = for name <- untracked, not Map.has_key?(committed, name), do: {name, "untracked"}
    added ++ others
  end

  # Each committed file the folder has with other bytes is modified, and one
  # it no longer has is deleted.
  defp compared(t, committed, sparse, {algo, budget}, opts) do
    Enum.reduce_while(committed, {:ok, [], budget}, fn {name, oid}, {:ok, acc, left} ->
      case compare(t, name, oid, algo, left, opts) do
        {:same, left} -> {:cont, {:ok, acc, left}}
        {:gone, left} -> {:cont, {:ok, deleted(acc, name, oid, sparse), left}}
        {entry, left} when is_map(entry) -> {:cont, {:ok, [entry | acc], left}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp deleted(acc, name, oid, sparse) do
    if MapSet.member?(sparse, name),
      do: acc,
      else: [%{name: name, change: "deleted", from: nil, oid: oid, path: nil, stat: nil} | acc]
  end

  defp compare(t, name, oid, algo, left, opts) do
    with {:file, path, stat} <- working(t, name, opts),
         {:ok, hashed, left} <- hashed(path, stat, algo, left) do
      if hashed == oid,
        do: {:same, left},
        else:
          {%{name: name, change: "modified", from: nil, oid: oid, path: path, stat: stat}, left}
    else
      :gone -> {:gone, left}
      :hidden -> {:same, left}
      {:error, reason} -> {:error, reason}
    end
  end

  # A file Code may open, nothing at the name, something there Code never
  # opens (a link, a folder's secret, a file with other names), or a fault.
  defp working(t, name, opts) do
    case Files.locate(t, name, opts) do
      {:ok, path, %{type: :regular} = stat} -> {:file, path, stat}
      {:ok, _path, _folder} -> :gone
      {:error, :access_required} -> presence(Path.join(t.cwd, name))
      {:error, reason} -> {:error, reason}
    end
  end

  defp presence(path) do
    case RawFile.lstat(path) do
      {:ok, _} -> :hidden
      {:error, reason} when reason in [:enoent, :enotdir] -> :gone
      {:error, reason} -> {:error, Folders.read_fault(reason)}
    end
  end

  defp found(t, new, opts) do
    Enum.reduce_while(new, {:ok, []}, fn {name, change}, {:ok, acc} ->
      case working(t, name, opts) do
        {:file, path, stat} ->
          entry = %{name: name, change: change, from: nil, oid: nil, path: path, stat: stat}
          {:cont, {:ok, [entry | acc]}}

        {:error, reason} ->
          {:halt, {:error, reason}}

        _absent ->
          {:cont, {:ok, acc}}
      end
    end)
  end

  # A deleted file whose exact bytes are a new file's was renamed to it,
  # each paired once, by name. An empty file is no rename.
  defp renamed(entries, found, {algo, left}) do
    gone = entries |> Enum.filter(&(&1.change == "deleted")) |> Enum.sort_by(& &1.name)

    if gone == [] do
      {:ok, entries ++ found}
    else
      with {:ok, hashed} <- hash_new(Enum.sort_by(found, & &1.name), algo, left) do
        {pairs, rest} = pair(hashed, Enum.group_by(gone, & &1.oid))
        kept = Enum.reject(entries, &(&1.change == "deleted" and &1.name in pairs.from))
        {:ok, kept ++ pairs.renamed ++ rest}
      end
    end
  end

  defp hash_new(found, algo, budget) do
    Enum.reduce_while(found, {:ok, [], budget}, fn entry, {:ok, acc, left} ->
      case hashed(entry.path, entry.stat, algo, left) do
        {:ok, oid, left} when entry.stat.size > 0 -> {:cont, {:ok, [{entry, oid} | acc], left}}
        {:ok, _empty, left} -> {:cont, {:ok, [{entry, nil} | acc], left}}
        :gone -> {:cont, {:ok, acc, left}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, acc, _left} -> {:ok, Enum.reverse(acc)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp pair(hashed, gone) do
    {pairs, rest, _gone} =
      Enum.reduce(hashed, {%{renamed: [], from: []}, [], gone}, fn {entry, oid}, {p, rest, g} ->
        case Map.get(g, oid, []) do
          [old | others] when oid != nil ->
            moved = %{entry | change: "renamed", from: old.name, oid: oid}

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

  # Git's blob ID of these raw bytes (`hash-object --no-filters`), read
  # through one descriptor while the file stays the one located. A file
  # whose bytes moved while it was read is changing, so it differs.
  defp hashed(_path, %{size: size}, _algo, left) when size > left,
    do: {:error, :directory_too_large}

  defp hashed(path, stat, algo, left) do
    case :file.open(path, [:binary, :raw, :read]) do
      {:ok, fd} ->
        try do
          with {:ok, oid} <- digest(fd, path, stat, algo), do: {:ok, oid, left - stat.size}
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
  # compared; a file past them has none.
  defp counts(t, entries, opts) do
    result =
      Enum.reduce_while(entries, {:ok, %{}, caps(opts).counted_bytes}, fn
        _entry, {:ok, acc, left} when left <= 0 ->
          {:halt, {:ok, acc, left}}

        entry, {:ok, acc, left} ->
          case lines(t, entry, opts) do
            {:ok, counts, used} -> {:cont, {:ok, Map.put(acc, entry.name, counts), left - used}}
            {:error, reason} -> {:halt, {:error, reason}}
          end
      end)

    with {:ok, acc, _left} <- result, do: {:ok, acc}
  end

  # A binary file, one past 4 MiB or one written since it was listed has
  # no counts; any other fault is the page's.
  defp lines(_t, %{change: "renamed"}, _opts), do: {:ok, {0, 0}, 0}

  defp lines(t, entry, opts) do
    with {:ok, old} <- old_bytes(t, entry, opts),
         {:ok, new} <- new_bytes(entry),
         {:ok, counts} <- text_lines(old, new, entry.name) do
      {:ok, counts, byte_size(old) + byte_size(new)}
    else
      {:error, reason} when reason in [:file_too_large, :file_changed] -> {:ok, nil, 0}
      {:error, reason} -> {:error, reason}
    end
  end

  defp text_lines(old, new, name) do
    if text?(old, name) and text?(new, name),
      do: Checkout.lines(old, new, name),
      else: {:ok, nil}
  end

  defp old_bytes(t, %{oid: oid}, opts) when is_binary(oid), do: Checkout.blob(t.root, oid, opts)
  defp old_bytes(_t, _new, _opts), do: {:ok, ""}

  defp new_bytes(%{change: "deleted"}), do: {:ok, ""}
  defp new_bytes(entry), do: Files.read(entry.path, entry.stat)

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

  # The page's files, as many as fit its budget. A deleted file's handle
  # names it alone; a working file's is `Files`' own, with the committed
  # blob a rename compares with.
  defp pack(ctx, slice, counts) do
    slice
    |> Enum.reduce_while({[], 0}, fn entry, {acc, size} ->
      item = item(ctx, entry, Map.get(counts, entry.name))
      n = size + byte_size(Jason.encode!(item)) + 1
      if n > @budget, do: {:halt, {acc, size}}, else: {:cont, {[item | acc], n}}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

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

  defp handle(%{change: "deleted", name: name}), do: %{deleted: name}

  defp handle(%{change: "renamed"} = entry),
    do: %{relative: entry.name, stamp: Files.stamp(entry.stat), blob: entry.oid}

  defp handle(entry), do: %{relative: entry.name, stamp: Files.stamp(entry.stat)}
end
