defmodule FermixCore.Harness.VendorConfig do
  @moduledoc """
  The repo-local vendor config a coding CLI runs on its own at launch,
  fingerprinted across every local coding-harness run (GAP3-1).

  Which files those are is each harness's own answer
  (`c:FermixCore.Coding.Harness.startup_files/0`), and every one of them is watched
  whichever harness runs. Each vendor protects its own config from its own agent and
  not the other's: a
  Codex child in `workspace-write` can write `.claude/settings.local.json`, and a
  Claude child can write `.codex/config.toml`. The file then runs, unconfined, at
  the next launch of the other CLI in that repo, and at the owner's own
  interactive launch there. Fermix is what composes the two vendors in one
  worktree, so it watches the seam:

    * **Admission** fingerprints those files in each
      watched directory and persists it on the row before the child spawns. The
      watched directories are the run's lock roots and every directory from a
      lock root down to the run's cwd: Claude reads its project settings in its
      cwd, and Codex layers config from its cwd up to the git root.
    * **Terminalization** fingerprints the same directories again (`changes/2`). A
      change is recorded on the row and named in the run's own notice (`note/1`).
    * **The next admission** into a root with an unresolved change refuses
      (`unresolved/2`) until the owner acknowledges it once through the sandbox
      `/confirm` flow, or the file is reverted or committed.

  Claude Code reads one file more in a linked worktree: the personal settings of
  the repository's main checkout (seen with 2.1.358), where it keeps them once for
  all its worktrees. So a worktree's run or turn watches that checkout too, for
  that file alone (`personal/1`). Who starts or ends there asks for the same review
  as in the checkout itself, and no other file of the checkout is any concern of
  the worktree's, which has its own.

  Whole files, never keys. A key-level allowlist would go stale with every
  vendor release. Several Code sessions and a run may work in one folder at
  once, so a change is no proof of who made it: whoever ends or starts there
  asks for the same review, which answers for them all
  (`Coding.Store.ConfigReview`). A file planted deeper than the run's cwd, for a
  later run started further down the tree, is outside the watch.

  One change is not flagged: the "Always allow" rule an owner has just
  confirmed, which its harness saves into one of these files
  (`c:FermixCore.Coding.Harness.rule_files/0`). That file is read just before the
  answer is relayed, and what it holds then and with the rule is kept with the
  checks there (`saved_rule/4`). A changed directory is taken as known only by
  who saw that file as it was then, and only when it alone changed and now holds
  exactly that plus the one rule in `permissions.allow` (`rule_saved?/4`). This
  is still a whole-file comparison, against the one content the owner approved a
  moment before, so any other edit, to that file or another, before the answer
  or after it, is still a change.

  A fingerprint is `%{dir => %{relative_path => entry}}`, where an entry is a
  content hash for a regular file (a symlink is followed, as the CLI follows it)
  or a marker for anything else; an absent file has no entry. A directory with
  no vendor config maps to `%{}`, so the terminal pass still covers it. A main
  checkout watched from a worktree says so in its entry (`"only"`), wherever the
  fingerprint is kept, and is compared by that file alone (`as_seen/2`).

  The names inside a tree are the child's own choosing, and what is shown of a
  change reaches the agent outside the untrusted-content frame and the owner in
  an approval prompt. So a changed tree is shown as its directory and a count,
  never by the names inside it, and every shown path is one line of visible text.
  """

  require Logger

  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Harnesses
  alias FermixCore.CommandRunner
  alias FermixCore.RawFile
  alias FermixCore.Sandbox.PathPolicy
  alias FermixCore.Tools.GitCommand

  # What the editor that a coding CLI drives runs and obeys as it starts, whichever
  # CLI it is: VS Code's auto-running tasks and settings. A harness names its own
  # (`c:FermixCore.Coding.Harness.startup_files/0`).
  @editor [{:file, ".vscode/tasks.json"}, {:file, ".vscode/settings.json"}]
  # In the files of a directory that is watched for the personal settings alone: which
  # files those are.
  @only "only"

  # The walk of a harness's tree visits at most this many entries (files and directories)
  # at most this deep, in sorted order, so a huge or hostile tree costs admission
  # a bounded read. Entries past the cap are not fingerprinted.
  @tree_max_visits 512
  @tree_max_depth 8
  # Vendor config files are small; one past this is marked by size, not read.
  @file_max_bytes 262_144
  @git_timeout_ms 5_000

  @type files :: %{String.t() => String.t()}
  @type fingerprint :: %{String.t() => files()}
  @type change :: %{String.t() => String.t() | boolean() | nil}
  @type changes :: %{String.t() => %{String.t() => change()}}
  @type unresolved :: %{run_id: String.t(), changes: changes()}
  @typedoc """
  A rule a harness is to save: its file in its directory, that file's entry in
  a fingerprint `before` it is saved, nil for none, and what the file holds once
  the rule is in it, as a digest of its settings and never the text.
  """
  @type saved_rule :: %{file: String.t(), before: String.t() | nil, holds: String.t()}
  @typedoc "Where the project's personal settings are, and the ones it shares."
  @type rule_dirs :: %{personal: String.t(), shared: String.t()}

  @doc """
  Fingerprints the auto-executing vendor config a run in `cwd` could obey: in
  each lock root and in every directory from a lock root down to `cwd`, and the
  personal settings of the checkouts `beside/1` them. Reads files.
  """
  @spec fingerprint([String.t()], String.t()) :: fingerprint()
  def fingerprint(lock_roots, cwd) when is_list(lock_roots) and is_binary(cwd) do
    (lock_roots ++ cwd_chain(lock_roots, cwd))
    |> Enum.uniq()
    |> Map.new(fn dir -> {dir, dir_fingerprint(dir)} end)
    |> Map.merge(Map.new(beside(lock_roots), &{&1, personal(&1)}))
  end

  @doc """
  The main checkouts whose personal settings a harness reads in `roots`: those of
  the linked worktrees among them. One inside `roots` is watched whole there and is
  none of these. Reads git's own files.
  """
  @spec beside([String.t()]) :: [String.t()]
  def beside(roots) when is_list(roots) do
    for root <- roots,
        main = Folders.main_checkout(root),
        not Enum.any?(roots, &inside?(main, &1)),
        uniq: true,
        do: main
  end

  @doc """
  The files of the main checkout `dir` as a linked worktree watches them. A link is
  followed and a file too large to read counts by its size, as for a run, so none
  keeps a worktree from starting that the CLI itself would let start. Reads the files
  a harness keeps once for a checkout, and no other.
  """
  @spec personal(String.t()) :: files()
  def personal(dir) when is_binary(dir) do
    names = checkout_files()

    for(name <- names, entry = entry(Path.join(dir, name)), do: {name, entry})
    |> Map.new()
    |> Map.put(@only, Enum.join(names, " "))
  end

  defp checkout_files, do: for({:checkout, name} <- startup_files(), do: name)

  # More than one harness can read the same.
  defp startup_files,
    do: Enum.uniq(Enum.flat_map(Harnesses.all(), & &1.startup_files()) ++ @editor)

  @doc """
  `files` of a directory as who has `seen` of it watches them: the personal settings
  alone where that is all they saw, else all of `files`. Pure.
  """
  @spec as_seen(files(), files()) :: files()
  def as_seen(files, %{@only => names}) when is_map(files),
    do: files |> Map.take(checkout_files()) |> Map.put(@only, names)

  def as_seen(files, seen) when is_map(files) and is_map(seen), do: files

  @doc "Whether these are the files of a directory watched for its personal settings alone. Pure."
  @spec personal?(map()) :: boolean()
  def personal?(files) when is_map(files), do: is_map_key(files, @only)

  @doc "`files` of a directory with the personal settings that `now` has, and no others. Pure."
  @spec with_personal(map(), map()) :: map()
  def with_personal(files, now) when is_map(files) and is_map(now),
    do: files |> Map.drop(checkout_files()) |> Map.merge(Map.take(now, checkout_files()))

  @doc """
  How the owner is told of file `name` of `dir`, whose place is `root`: by its path
  in it, and by its tree's where it is in one. The one file watched outside it is the main
  checkout's, whose own path is not told. Pure.
  """
  @spec told(String.t(), String.t(), String.t()) :: String.t()
  def told(root, dir, name) when is_binary(root) and is_binary(dir) and is_binary(name) do
    if inside?(dir, root),
      do: Path.relative_to(Path.join(dir, tree(name) || name), root),
      else: name <> " (main checkout)"
  end

  @doc "Whether `dir` is `root` or in it. Pure."
  @spec inside?(String.t(), String.t()) :: boolean()
  def inside?(dir, root) when is_binary(dir) and is_binary(root),
    do: dir == root or under?(dir, root)

  @doc """
  A settings review must bind whole, readable files inside the approved checkout.
  A size marker or a partial tree cannot identify the changes being accepted. A
  linked worktree's main checkout is with them (`beside/1`).
  """
  @spec project(String.t(), String.t() | [String.t()]) :: {:ok, fingerprint()} | {:error, atom()}
  def project(root, cwd) when is_binary(root) and is_binary(cwd) do
    case cwd_chain([root], cwd) do
      [^root | _] = dirs ->
        beside = beside([root])
        project(root, dirs ++ beside, beside)

      _ ->
        {:error, :config_unverifiable}
    end
  end

  def project(root, dirs) when is_binary(root) and is_list(dirs),
    do: project(root, dirs, beside([root]))

  def project(_, _), do: {:error, :config_too_large}

  defp project(root, dirs, beside) when length(dirs) <= 128 do
    Enum.reduce_while(dirs, {:ok, %{}}, fn dir, {:ok, acc} ->
      case project_dir(root, beside, dir) do
        {:ok, files} -> {:cont, {:ok, Map.put(acc, dir, files)}}
        {:error, :config_too_large} -> {:halt, {:error, :config_too_large}}
        _ -> {:halt, {:error, :config_unverifiable}}
      end
    end)
  end

  defp project(_root, _dirs, _beside), do: {:error, :config_too_large}

  defp project_dir(root, beside, dir) do
    if dir in beside do
      {:ok, personal(dir)}
    else
      with true <- inside?(dir, root),
           {:ok, ^dir} <- PathPolicy.resolve_links(dir),
           do: project_files(root, dir)
    end
  end

  defp project_files(root, dir) do
    with {:ok, names} <- whole(entries(dir)),
         {:ok, paths} <- PathPolicy.resolve_all(Enum.map(names, &Path.join(dir, &1))) do
      names |> Enum.zip(paths) |> Enum.reduce_while({:ok, %{}}, &project_file(&1, &2, root))
    end
  end

  # Every entry by its name, or why the folder cannot be bound whole.
  defp whole(entries) do
    cond do
      :limit in entries -> {:error, :config_too_large}
      :unreadable in entries -> {:error, :config_unverifiable}
      Enum.all?(entries, &String.valid?/1) -> {:ok, entries}
      true -> {:error, :config_unverifiable}
    end
  end

  defp project_file({name, path}, {:ok, acc}, root) do
    case under?(path, root) and entry(path) do
      nil -> {:cont, {:ok, acc}}
      "sha256:" <> _ = digest -> {:cont, {:ok, Map.put(acc, name, digest)}}
      "oversize" <> _ -> {:halt, {:error, :config_too_large}}
      _outside_or_unreadable -> {:halt, {:error, :config_unverifiable}}
    end
  end

  @doc """
  What the harness `agent` saves for an "Always allow" whose own permission `update`
  adds the one rule `match` to a watched file in one of `dirs`: the directory,
  and the file as it is and as it is with that rule added. `:none` for an update
  that saves no one rule in a watched file (this session, the user's own
  settings, another vendor's); an error when the file is not settings a rule can
  be added to. Reads one file.
  """
  @spec saved_rule(String.t(), map(), String.t(), rule_dirs()) ::
          {:ok, String.t(), saved_rule()} | :none | {:error, atom()}
  def saved_rule(agent, update, match, %{personal: _, shared: _} = dirs)
      when is_binary(agent) and is_map(update) and is_binary(match) do
    case update do
      %{
        "type" => "addRules",
        "behavior" => "allow",
        "destination" => place,
        "rules" => [%{"toolName" => tool, "ruleContent" => content}]
      }
      when is_binary(tool) and is_binary(content) ->
        added(rule_files(agent)[place], {tool, content, match}, dirs)

      _saves_no_one_rule ->
        :none
    end
  end

  defp rule_files(agent) do
    if Harnesses.can?(agent, :rule_files),
      do: Harnesses.fetch!(agent).rule_files(),
      else: %{}
  end

  defp added(nil, _rule, _dirs), do: :none

  defp added(file, {tool, content, match}, dirs) do
    dir = if file in checkout_files(), do: dirs.personal, else: dirs.shared

    with :ok <- check(tool <> "(" <> content <> ")" == match, :rule_mismatch),
         {:ok, held, before} <- settings(Path.join(dir, file)),
         {:ok, now} <- object(held),
         {:ok, allowed} <- allowed(now) do
      holds = settings_digest(now, [written(tool, content) | allowed])
      {:ok, dir, %{file: file, before: before, holds: holds}}
    end
  end

  # A rule as Claude Code writes it: the marks it reads a rule by are escaped.
  defp written(tool, content),
    do: tool <> "(" <> String.replace(content, ["\\", "(", ")"], &("\\" <> &1)) <> ")"

  @doc """
  Whether what `dir` holds `now` differs from what it held `before` (both one
  directory's files of a fingerprint) by exactly the rule `saved` names: only
  its one file changed, from what it was when the rule was allowed, and that
  file now holds those settings with the rule added to `permissions.allow`,
  every other key and value as it was. A file that was absent holds that rule
  alone. Reads that one file.
  """
  @spec rule_saved?(String.t(), files(), files(), saved_rule()) :: boolean()
  def rule_saved?(dir, before, now, %{file: file, before: was, holds: holds})
      when is_binary(dir) and is_map(before) and is_map(now) and is_binary(holds) do
    with true <- before[file] == was and Map.delete(before, file) == Map.delete(now, file),
         {:ok, bytes, digest} <- settings(Path.join(dir, file)),
         true <- digest == now[file],
         {:ok, %{} = content} <- object(bytes),
         {:ok, allowed} <- allowed(content) do
      settings_digest(content, allowed) == holds
    else
      _ -> false
    end
  end

  defp check(true, _why), do: :ok
  defp check(false, why), do: {:error, why}

  # A watched settings file's bytes and the entry its fingerprint gives
  # them, or `:absent` with none. Only a regular file is ever opened.
  defp settings(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size <= @file_max_bytes ->
        bounded(path)

      {:error, reason} when reason in [:enoent, :enotdir] ->
        {:ok, :absent, nil}

      _ ->
        {:error, :config_unverifiable}
    end
  end

  defp bounded(path) do
    case File.open(path, [:read, :binary], &IO.binread(&1, @file_max_bytes + 1)) do
      {:ok, bytes} when is_binary(bytes) and byte_size(bytes) <= @file_max_bytes ->
        {:ok, bytes, hash(bytes)}

      {:ok, :eof} ->
        {:ok, "", hash("")}

      _ ->
        {:error, :config_unverifiable}
    end
  end

  defp object(:absent), do: {:ok, :absent}

  defp object(bytes) do
    case Jason.decode(bytes) do
      {:ok, %{} = object} -> {:ok, object}
      _ -> {:error, :invalid_settings}
    end
  end

  # A file that was absent allows nothing yet.
  defp allowed(:absent), do: {:ok, []}

  defp allowed(settings) do
    with %{} = permissions <- Map.get(settings, "permissions", %{}),
         allow when is_list(allow) <- Map.get(permissions, "allow", []) do
      {:ok, allow}
    else
      _ -> {:error, :invalid_settings}
    end
  end

  # The settings with `allow` as their rules, in no order, since Claude Code may
  # put a rule anywhere. Every other key and value counts as it is.
  defp settings_digest(:absent, allow), do: settings_digest(%{}, allow)

  defp settings_digest(settings, allow) do
    permissions = settings |> Map.get("permissions", %{}) |> Map.put("allow", Enum.uniq(allow))
    sorted = Map.update!(permissions, "allow", &Enum.sort/1)

    settings
    |> Map.put("permissions", sorted)
    |> :erlang.term_to_binary([:deterministic])
    |> hash()
  end

  @doc """
  Re-fingerprints the directories of `start` and returns what changed since, per
  directory and relative path:
  `%{"before" => entry, "after" => entry, "commit_clears" => bool}`.
  `commit_clears` records that git saw the file dirty when the run ended, so a
  later commit may clear it: a run that committed its own change must not get it
  cleared by a clean status later. Reads files and runs git; `opts[:supervised]`
  is the CommandRunner seam.
  """
  @spec changes(fingerprint(), keyword()) :: changes()
  def changes(start, opts \\ []) when is_map(start) and is_list(opts) do
    start
    |> Enum.map(fn {dir, before} -> {dir, changed_files(dir, before)} end)
    |> Enum.reject(fn {_dir, files} -> files == %{} end)
    |> Map.new(fn {dir, files} -> {dir, mark_commit_clears(dir, files, opts)} end)
  end

  @doc """
  The part of `changes` still unresolved, in the same shape: files not back to
  their pre-run content, and not committed since the run ended. Reads files and
  runs git; `opts[:supervised]` is the CommandRunner seam.
  """
  @spec unresolved(changes(), keyword()) :: changes()
  def unresolved(changes, opts \\ []) when is_map(changes) and is_list(opts) do
    changes
    |> Enum.map(fn {root, files} -> {root, unresolved_in(root, files, opts)} end)
    |> Enum.reject(fn {_root, files} -> files == %{} end)
    |> Map.new()
  end

  @doc """
  Whether any changed file is one a run in `roots` could obey: it lies under one of
  them, or is the personal settings of a checkout `beside/1` them. Reads git's own
  files.
  """
  @spec touches?(changes(), [String.t()]) :: boolean()
  def touches?(changes, roots) when is_map(changes) and is_list(roots) do
    places =
      roots ++ for(dir <- beside(roots), name <- checkout_files(), do: Path.join(dir, name))

    Enum.any?(paths(changes), fn path -> Enum.any?(places, &inside?(path, &1)) end)
  end

  @doc """
  The line a run's own notice carries when it changed vendor config — `""`
  otherwise. Derived from the row, so a retried delivery says it too. Pure.
  """
  @spec note(map()) :: String.t()
  def note(%{vendor_config_changes: changes}) when is_map(changes) and map_size(changes) > 0 do
    "This run changed coding-harness config that runs on its own when a coding harness " <>
      "starts: #{Enum.map_join(shown(changes), ", ", &label/1)}. The next coding run there " <>
      "waits for the owner to acknowledge it once, unless it is reverted or committed first."
  end

  def note(_row), do: ""

  @doc """
  The refusal for a launch with no approval surface (a scheduled job, a
  client-owned surface): names the run, the files and each way to clear it. A
  bare `/confirm` has no token here, so it names the step that raises the
  prompt: a coding run asked for from a chat.
  """
  @spec guidance(unresolved()) :: String.t()
  def guidance(%{run_id: run_id, changes: changes}) when is_binary(run_id) and is_map(changes) do
    "Coding run #{run_id} changed coding-harness config that runs on its own when a " <>
      "coding harness starts: #{Enum.map_join(shown(changes), ", ", &label/1)}. No coding " <>
      "run starts there until the owner clears it: ask Fermix in a chat to start the " <>
      "coding run there and confirm the change when asked, or revert or commit the change."
  end

  @doc """
  The owner-facing approval prompt, ahead of its `/confirm` line. A path reached
  through a link, its own or a parent directory's, is shown with where it lands,
  since acknowledging it trusts whatever writes there later. Reads links.
  """
  @spec acknowledgment_prompt(unresolved()) :: String.t()
  def acknowledgment_prompt(%{run_id: run_id, changes: changes})
      when is_binary(run_id) and is_map(changes) do
    """
    Coding run #{run_id} changed config that coding harnesses run on their own when they start here:

    #{Enum.map_join(shown(changes), "\n", &prompt_line/1)}

    Check it is a change you expect before the next coding run starts.
    """
    |> String.trim()
  end

  # --- Display ------------------------------------------------------------

  # What is shown of `changes`, one `{{path, kind}, count}` per line, sorted by
  # path: a fixed-list file as itself, and a watched tree as its directory with
  # how many of its files changed, so no name inside a tree is ever shown.
  defp shown(changes) do
    changes
    |> Enum.flat_map(fn {dir, files} -> Enum.map(Map.keys(files), &shown_as(dir, &1)) end)
    |> Enum.frequencies()
    |> Enum.sort()
  end

  defp shown_as(dir, rel) do
    case tree(rel) do
      nil -> {Path.join(dir, rel), :file}
      tree -> {Path.join(dir, tree), :tree}
    end
  end

  # The watched tree that a file is in.
  defp tree(rel), do: Enum.find(trees(), &(rel == &1 or String.starts_with?(rel, &1 <> "/")))

  defp label({{path, :file}, _one}), do: printable(path)
  defp label({{path, :tree}, 1}), do: printable(path) <> "/ (1 file)"
  defp label({{path, :tree}, count}), do: printable(path) <> "/ (#{count} files)"

  defp prompt_line({{path, _kind}, _count} = shown) do
    case PathPolicy.canonical_path(path) do
      ^path -> label(shown)
      target -> label(shown) <> " (a link to #{printable(target)})"
    end
  end

  # One line of visible text whoever chose the name (a link's target is its
  # maker's text): a byte that is not UTF-8 becomes U+FFFD, and a character that
  # could break a line, hide text or reorder it (a control or format character,
  # a line or paragraph separator) is written as its `\u{...}` escape.
  defp printable(path) do
    path
    |> String.replace_invalid()
    |> String.replace(~r/[\p{C}\p{Zl}\p{Zp}]/u, &escape/1)
  end

  defp escape(<<codepoint::utf8>>), do: "\\u{" <> Integer.to_string(codepoint, 16) <> "}"

  # --- Fingerprints -------------------------------------------------------

  # The directories from a lock root down to `cwd`, spelled under that root. A
  # lock root is spelled physically (git's toplevel, a sandbox-resolved
  # `add_dirs` entry), so `cwd` is too before its ancestors are compared.
  defp cwd_chain(lock_roots, cwd) do
    cwd
    |> PathPolicy.canonical_path()
    |> Path.split()
    |> Enum.scan(&Path.join(&2, &1))
    |> Enum.filter(fn dir -> Enum.any?(lock_roots, &(dir == &1 or under?(dir, &1))) end)
  end

  @doc "The fingerprint of one directory. Reads files."
  @spec files(String.t()) :: files()
  def files(dir) when is_binary(dir), do: dir_fingerprint(dir)

  defp entries(dir) do
    files = for {kind, name} <- startup_files(), kind != :tree, do: name
    files ++ Enum.flat_map(trees(), &tree_files(dir, &1))
  end

  defp trees, do: for({:tree, name} <- startup_files(), do: name)

  defp dir_fingerprint(dir) do
    entries(dir)
    |> Enum.filter(&is_binary/1)
    |> Enum.map(fn rel -> {rel, entry(Path.join(dir, rel))} end)
    |> Enum.reject(fn {_rel, entry} -> is_nil(entry) end)
    |> Map.new()
  end

  # Breadth-first, sorted, never following a symlinked directory, bounded by
  # `@tree_max_visits` and `@tree_max_depth`.
  defp tree_files(root, tree), do: walk(root, [{tree, 0}], [], 0)

  defp walk(_root, [], files, _visits), do: Enum.reverse(files)
  defp walk(_root, _queue, files, visits) when visits >= @tree_max_visits, do: [:limit | files]

  defp walk(root, [{issue, _} | queue], files, visits) when is_atom(issue),
    do: walk(root, queue, [issue | files], visits + 1)

  defp walk(root, [{rel, depth} | queue], files, visits) do
    case RawFile.lstat(Path.join(root, rel)) do
      {:ok, %File.Stat{type: :directory}} ->
        walk(root, queue ++ children(root, rel, depth), files, visits + 1)

      {:ok, _file_or_link} ->
        walk(root, queue, [rel | files], visits + 1)

      {:error, :enoent} ->
        walk(root, queue, files, visits + 1)

      {:error, _reason} ->
        walk(root, queue, [:unreadable | files], visits + 1)
    end
  end

  defp children(_root, _rel, depth) when depth >= @tree_max_depth, do: [{:limit, depth}]

  defp children(root, rel, depth) do
    case RawFile.ls(Path.join(root, rel)) do
      {:ok, names} -> names |> Enum.sort() |> Enum.map(&{Path.join(rel, &1), depth + 1})
      {:error, _unreadable} -> [{:unreadable, depth}]
    end
  end

  @doc """
  What a fingerprint says of the file at `path`: a digest of its content, a
  marker for anything but a readable regular file, nil for none. Only a regular
  file is ever opened, so a FIFO planted in place of a settings file cannot block
  admission.
  """
  @spec entry(Path.t()) :: String.t() | nil
  def entry(path) when is_binary(path) do
    case RawFile.stat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size > @file_max_bytes ->
        "oversize:#{size}"

      {:ok, %File.Stat{type: :regular}} ->
        content_entry(path)

      {:ok, %File.Stat{type: type}} ->
        "type:#{type}"

      {:error, reason} when reason in [:enoent, :enotdir] ->
        nil

      {:error, reason} ->
        "unreadable:#{reason}"
    end
  end

  # Bounded read: a file that grew past the cap since `stat` is marked, not hashed.
  defp content_entry(path) do
    case RawFile.read(path, @file_max_bytes + 1) do
      {:ok, bytes} when byte_size(bytes) > @file_max_bytes -> "oversize"
      {:ok, bytes} -> hash(bytes)
      {:error, reason} -> "unreadable:#{reason}"
    end
  end

  defp hash(bytes), do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  # --- Changes ------------------------------------------------------------

  defp changed_files(dir, before) do
    now = dir |> dir_fingerprint() |> as_seen(before)

    (Map.keys(before) ++ Map.keys(now))
    |> Enum.uniq()
    |> Enum.reject(&(Map.get(before, &1) == Map.get(now, &1)))
    |> Map.new(&{&1, %{"before" => Map.get(before, &1), "after" => Map.get(now, &1)}})
  end

  # A git that cannot answer counts every file clean, the conservative reading:
  # a later commit then never clears it, only a revert or the owner.
  defp mark_commit_clears(dir, files, opts) do
    rels = Map.keys(files)
    clean = clean_paths(dir, rels, opts, MapSet.new(rels))

    Map.new(files, fn {rel, change} ->
      {rel, Map.put(change, "commit_clears", rel not in clean)}
    end)
  end

  # A git that cannot answer here proves nothing committed.
  defp unresolved_in(root, files, opts) do
    pending = Enum.reject(files, fn {rel, change} -> reverted?(root, rel, change) end)
    clean = clean_paths(root, committable(pending), opts, MapSet.new())

    for {rel, change} <- pending, rel not in clean, into: %{}, do: {rel, change}
  end

  defp reverted?(root, rel, change), do: entry(Path.join(root, rel)) == change["before"]

  # Only a file git saw dirty when its run ended can be cleared by a later commit.
  defp committable(pending), do: for({rel, %{"commit_clears" => true}} <- pending, do: rel)

  defp paths(changes) do
    changes
    |> Enum.flat_map(fn {root, files} -> Enum.map(Map.keys(files), &Path.join(root, &1)) end)
    |> Enum.sort()
  end

  defp under?(path, root), do: String.starts_with?(path, String.trim_trailing(root, "/") <> "/")

  # --- Git ----------------------------------------------------------------

  # The subset of `rels` git reports clean in `root`: tracked and unmodified, or
  # absent and untracked. `--ignored` lists a gitignored file, so an ignored
  # settings.local.json never passes for committed. A listed path is matched by
  # suffix because porcelain paths are relative to the repository root, which a
  # watched directory need not be, and stderr shares the stream; a stray match
  # only counts a file dirty. A git that cannot run, or answers non-zero (outside
  # any worktree, or unable to read one), proves nothing and answers `if_unknown`,
  # chosen by the caller as its conservative reading, and says so in the log.
  defp clean_paths(_root, [], _opts, _if_unknown), do: MapSet.new()

  defp clean_paths(root, rels, opts, if_unknown) do
    with {:ok, git} <- GitCommand.executable(),
         {:ok, %{exit: 0, stdout: out}} <- git_status(git, root, rels, opts) do
      listed = out |> String.split(<<0>>, trim: true) |> Enum.map(&porcelain_path/1)
      rels |> Enum.reject(&listed?(&1, listed)) |> MapSet.new()
    else
      {:ok, %{exit: code}} -> git_unavailable(root, {:exit, code}, if_unknown)
      {:error, reason} -> git_unavailable(root, reason, if_unknown)
    end
  end

  # `core.fsmonitor=false` and `--no-optional-locks`: the status runs in a tree a
  # vendor child just wrote to, so it must launch no configured monitor and take
  # no index lock the owner's own git could trip over.
  defp git_status(git, root, rels, opts) do
    args =
      ["-c", "core.fsmonitor=false", "--no-optional-locks", "status", "--porcelain=v1", "-z"] ++
        ["--ignored=matching", "--untracked-files=all", "--no-renames", "--" | rels]

    CommandRunner.run(git, args,
      cwd: root,
      timeout_ms: @git_timeout_ms,
      supervised: Keyword.get(opts, :supervised, true)
    )
  end

  defp porcelain_path(<<_xy::binary-size(3), path::binary>>), do: path
  defp porcelain_path(short), do: short

  defp listed?(rel, listed),
    do: Enum.any?(listed, &(&1 == rel or String.ends_with?(&1, "/" <> rel)))

  defp git_unavailable(root, reason, if_unknown) do
    Logger.warning(
      "vendor-config commit check got no answer from git in #{root}: #{inspect(reason)}; " <>
        "only a revert or the owner's acknowledgment resolves a change there"
    )

    if_unknown
  end
end
