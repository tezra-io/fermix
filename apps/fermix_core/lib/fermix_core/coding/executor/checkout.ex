defmodule FermixCore.Coding.Executor.Checkout do
  @moduledoc """
  Read Git object bytes and compare the approved working file directly.
  Never run a checkout's diff driver, filter, hook or shell fragment.
  `head/2` and `version/4` find Git with `opts[:find_executable]` (default
  `System.find_executable/1`), which tests inject to stay hermetic, and
  `lines/4` finds `diff` the same way.
  """
  require Logger
  alias FermixCore.Coding.Executor.Files
  alias FermixCore.Coding.Protocol
  alias FermixCore.CommandRunner

  @limit 4_194_304
  @run_ms 10_000
  # How long a caller waits for a comparison past its diff's own limit.
  @grace_ms 2_000
  @git ~w(--no-pager --no-optional-locks --literal-pathspecs --no-replace-objects
          -c core.fsmonitor=false -c core.hooksPath=/dev/null)
  # A partial clone's promisor remote is a URL the checkout names, such as
  # `ext::` which runs a command. Git from 2.45 fetches nothing lazily; any
  # Git allows only the transports GIT_ALLOW_PROTOCOL lists, whatever the
  # checkout's `protocol.*.allow`. It lists one no Git has, since a port
  # drops a variable whose value is empty.
  @env [
    {"GIT_ALLOW_PROTOCOL", "none"},
    {"GIT_CONFIG_NOSYSTEM", "1"},
    {"GIT_CONFIG_GLOBAL", "/dev/null"},
    {"GIT_TERMINAL_PROMPT", "0"},
    {"GIT_NO_LAZY_FETCH", "1"},
    {"LANG", "C"},
    {"PATH", "/usr/bin:/bin"}
  ]
  @oid ~r/\A(?:[a-f0-9]{40}|[a-f0-9]{64})\z/

  @doc """
  The unified diff of a working text `file` against HEAD: against its own
  path's committed bytes, or against the committed blob `from` names for a
  file renamed from it (`Executor.Changes`).
  """
  @spec diff(map(), map(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def diff(t, file, from \\ nil)

  def diff(t, %{mime: "text/plain"} = file, from) when is_map(t) do
    with {:ok, base} <- head(t.root),
         {:ok, old} <- before(t, file.relative, base, from),
         {:ok, "text/plain"} <- Files.mime(old, file.relative),
         {:ok, patch} <- compare(old, file.bytes, file.relative) do
      data = %{
        base: base,
        content_hash: file.sha256,
        mime: "text/x-diff",
        sha256: Files.sha256(patch),
        bytes: patch,
        size: byte_size(patch)
      }

      {:ok, Map.merge(file, data)}
    else
      {:ok, _} -> {:error, :unsupported_format}
      {:error, reason} -> {:error, reason}
    end
  end

  def diff(_, _, _), do: {:error, :unsupported_format}

  defp before(t, rel, base, nil), do: version(t, rel, base)
  defp before(t, _rel, _base, from), do: blob(t.root, from)

  @doc """
  The diff of a committed file the working folder no longer has: every
  line of its committed blob `oid` removed.
  """
  @spec removal(map(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def removal(t, rel, oid) when is_map(t) and is_binary(rel) and is_binary(oid) do
    with {:ok, base} <- head(t.root),
         {:ok, old} <- blob(t.root, oid),
         {:ok, "text/plain"} <- Files.mime(old, rel),
         {:ok, patch} <- compare(old, "", rel) do
      {:ok,
       %{
         deleted: rel,
         base: base,
         mime: "text/x-diff",
         sha256: Files.sha256(patch),
         bytes: patch,
         size: byte_size(patch)
       }}
    else
      {:ok, _} -> {:error, :unsupported_format}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  How many lines `diff/3` adds and removes from `old` to `new`, both text:
  the `+` and `-` lines of their unified diff below its two header lines.
  It ends by `opts[:deadline]` as `run_git/3` does.
  """
  @spec lines(binary(), binary(), String.t(), keyword()) ::
          {:ok, {non_neg_integer(), non_neg_integer()}} | {:error, term()}
  def lines(old, new, rel, opts)
      when is_binary(old) and is_binary(new) and is_binary(rel) and is_list(opts) do
    with {:ok, limit} <- time_left(opts[:deadline]),
         {:ok, patch} <- compare(old, new, rel, limit, opts),
         do: {:ok, counted(patch)}
  end

  defp counted(""), do: {0, 0}

  defp counted(patch) do
    patch
    |> String.split("\n")
    |> Enum.drop(2)
    |> Enum.reduce({0, 0}, fn
      "+" <> _, {added, removed} -> {added + 1, removed}
      "-" <> _, {added, removed} -> {added, removed + 1}
      _context, counts -> counts
    end)
  end

  @doc "The bytes of the committed blob `oid`, at most 4 MiB (`file_too_large`)."
  @spec blob(String.t(), String.t(), keyword()) :: {:ok, binary()} | {:error, term()}
  def blob(root, oid, opts \\ []) when is_binary(root) and is_binary(oid) and is_list(opts) do
    if Regex.match?(@oid, oid),
      do: git(root, ["cat-file", "blob", oid], opts),
      else: {:error, :invalid_reference}
  end

  @doc "Report the base, index and working state for the exact selected file."
  @spec evidence(map(), map(), String.t()) :: {:ok, map()} | {:error, term()}
  def evidence(t, file, base) when is_map(t) and is_map(file) and is_binary(base) do
    rel = Path.relative_to(Path.join(t.cwd, file.relative), t.root)

    with {:ok, tree} <- git(t.root, ["ls-tree", "-z", base, "--", rel]),
         {:ok, stage} <- git(t.root, ["ls-files", "--stage", "-z", "--", rel]),
         {:ok, original} <- object(t.root, tree),
         {:ok, index} <- staged(t.root, stage),
         true <- String.valid?(original) and String.valid?(index),
         true <- byte_size(original) + byte_size(index) <= 393_216,
         {:ok, left} <- compare(original, index, file.relative),
         {:ok, right} <- compare(index, file.bytes, file.relative) do
      {:ok,
       %{
         name: file.relative,
         untracked: stage == "",
         staged: tree == "" != (stage == "") or original != index,
         unstaged: stage != "" and index != file.bytes,
         base_digest: Files.sha256(original),
         index_digest: Files.sha256(index),
         staged_diff: left,
         unstaged_diff: right,
         sha256: file.sha256,
         bytes: file.size
       }}
    else
      # A file whose committed or staged bytes are not text, or too many to
      # review, has no evidence; a Git or comparison fault keeps its code.
      false -> {:error, :evidence_unavailable}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Which of these files, relative to the task's folder, differ from the
  commit as `diff/2` compares them: the raw working bytes against the
  committed blob, with no filter run. A file the commit lacks differs.
  """
  @spec changed(map(), [String.t()]) :: {:ok, MapSet.t()} | {:error, term()}
  def changed(_t, []), do: {:ok, MapSet.new()}

  def changed(t, relatives) when is_map(t) and is_list(relatives) and length(relatives) <= 10 do
    names = Enum.map(relatives, &Path.relative_to(Path.join(t.cwd, &1), t.root))

    with {:ok, base} <- head(t.root),
         {:ok, tree} <- git(t.root, ["ls-tree", "-z", base, "--" | names]),
         {:ok, data} <- git(t.root, ["hash-object", "--no-filters", "--" | names]) do
      committed = committed(tree)
      working = String.split(data, "\n", trim: true)

      differ =
        for {rel, name, oid} <- Enum.zip([relatives, names, working]),
            Map.get(committed, name) != oid,
            into: MapSet.new(),
            do: rel

      {:ok, differ}
    end
  end

  defp committed(tree) do
    for entry <- String.split(tree, <<0>>, trim: true),
        [meta, name] <- [:binary.split(entry, "\t")],
        [_mode, "blob", oid] <- [String.split(meta)],
        into: %{},
        do: {name, oid}
  end

  defp staged(_, ""), do: {:ok, ""}

  defp staged(root, data) do
    with [meta, _] <- :binary.split(data, "\t"),
         [mode, hash, "0"] when mode in ["100644", "100755"] <- String.split(meta),
         true <- Regex.match?(@oid, hash) do
      git(root, ["cat-file", "blob", hash])
    else
      _ -> {:error, :evidence_unavailable}
    end
  end

  @doc """
  The commit the checkout at `root` is on. A repository with no commit and
  a folder outside Git are `no_commit`: there is nothing to compare with.
  A repository Git cannot read is `invalid_git_directory`.
  """
  @spec head(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def head(root, opts \\ []) when is_binary(root) and is_list(opts) do
    case run_git(root, ~w(rev-parse --verify --quiet HEAD), opts) do
      {:ok, data} -> commit(String.trim(data))
      # `--quiet` makes a HEAD that names no commit exit 1, saying nothing.
      {:error, {:exit, 1}} -> {:error, :no_commit}
      {:error, {:exit, 128}} -> outside(root)
      {:error, {:exit, _code}} -> {:error, :invalid_git_directory}
      {:error, reason} -> {:error, reason}
    end
  end

  defp commit(name) do
    if Regex.match?(@oid, name), do: {:ok, name}, else: {:error, :invalid_git_directory}
  end

  # Git finds no repository in a folder outside Git, which has no commit to
  # compare with, and in one whose `.git` it cannot read, which is a fault.
  defp outside(root) do
    case File.lstat(Path.join(root, ".git")) do
      {:error, :enoent} -> {:error, :no_commit}
      {:ok, _unreadable} -> {:error, :invalid_git_directory}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The bytes of `path` at commit `rev`, empty when the commit lacks it. A
  revision that names no commit, or a path outside the checkout, has no
  version to compare with (`diff_unavailable`); a Git fault keeps its code.
  """
  @spec version(map(), String.t(), String.t(), keyword()) :: {:ok, binary()} | {:error, term()}
  def version(t, path, rev, opts \\ [])
      when is_map(t) and is_binary(path) and is_binary(rev) and is_list(opts) do
    name = Path.relative_to(Path.join(t.cwd, path), t.root)

    with true <- Regex.match?(@oid, rev) and Path.type(name) == :relative,
         {:ok, entry} <- git(t.root, ["ls-tree", "-z", rev, "--", name], opts) do
      object(t.root, entry, opts)
    else
      false -> {:error, :diff_unavailable}
      {:error, reason} -> {:error, reason}
    end
  end

  defp object(root, entry, opts \\ [])
  defp object(_root, "", _opts), do: {:ok, ""}

  defp object(root, entry, opts) do
    with [meta, _] <- :binary.split(entry, "\t"),
         [mode, "blob", oid] when mode in ["100644", "100755"] <- String.split(meta),
         true <- Regex.match?(@oid, oid) do
      git(root, ["cat-file", "blob", oid], opts)
    else
      _ -> {:error, :unsupported_object}
    end
  end

  @doc """
  Run Git's plumbing `args` in the checkout at `root`, with none of its
  configuration that runs a program: no pager, hook, fsmonitor, replace
  object, system or global configuration, and its standard error dropped.
  Git that ran and refused (a repository it cannot read, or an object or
  revision the repository lacks) is `invalid_git_directory`.
  """
  @spec git(String.t(), [String.t()], keyword()) :: {:ok, binary()} | {:error, term()}
  def git(root, args, opts \\ []) when is_binary(root) and is_list(args) and is_list(opts) do
    case run_git(root, args, opts) do
      {:error, {:exit, _code}} -> {:error, :invalid_git_directory}
      result -> result
    end
  end

  @doc """
  As `git/3`, with the exit status of Git that ran and refused as
  `{:exit, status}`. Git runs for at most #{div(@run_ms, 1_000)} seconds, and no
  later than `opts[:deadline]` (monotonic milliseconds) when one is given;
  past either it is `executor_timeout`.
  """
  @spec run_git(String.t(), [String.t()], keyword()) :: {:ok, binary()} | {:error, term()}
  def run_git(root, args, opts) when is_binary(root) and is_list(args) and is_list(opts) do
    with {:ok, binary} <- executable("git", :git_unavailable, opts),
         {:ok, limit} <- time_left(opts[:deadline]) do
      case CommandRunner.run(binary, @git ++ args, options(root, limit)) do
        {:ok, %{exit: 0, truncated?: false, stdout: data}} -> {:ok, data}
        {:ok, %{truncated?: true}} -> {:error, :file_too_large}
        {:ok, %{exit: code}} -> {:error, {:exit, code}}
        {:error, {:timeout, _ms}} -> {:error, :executor_timeout}
        {:error, reason} -> not_run(reason)
      end
    end
  end

  defp time_left(nil), do: {:ok, @run_ms}

  defp time_left(deadline) when is_integer(deadline) do
    left = deadline - System.monotonic_time(:millisecond)
    if left > 0, do: {:ok, min(left, @run_ms)}, else: {:error, :executor_timeout}
  end

  defp not_run(reason) do
    Logger.warning("Code could not run git: #{inspect(reason)}")
    {:error, :git_unavailable}
  end

  # A computer without Git cannot read the checkout (`git_unavailable`); one
  # without `diff` cannot compare (`diff_unavailable`).
  defp executable(tool, missing, opts) do
    case Keyword.get(opts, :find_executable, &System.find_executable/1).(tool) do
      nil -> {:error, missing}
      exe -> {:ok, exe}
    end
  end

  # Standard error is dropped, so a warning never reads as output.
  defp options(root, limit) do
    [
      cwd: root,
      env: @env,
      env_mode: :replace,
      stderr: :discard,
      timeout_ms: limit,
      max_output_bytes: @limit
    ]
  end

  defp compare(old, new, rel, limit \\ @run_ms, opts \\ [])
  defp compare(data, data, _rel, _limit, _opts), do: {:ok, ""}

  # A comparison's private files are a task's own, which removes them on
  # every path: a caller that ends meanwhile, killed or past its wait,
  # leaves the task to finish its bounded diff and clean up.
  defp compare(old, new, rel, limit, opts) do
    sup = Keyword.get(opts, :task_supervisor, FermixCore.TaskSupervisor)
    task = Task.Supervisor.async_nolink(sup, fn -> compared(old, new, rel, limit, opts) end)

    case Task.yield(task, limit + @grace_ms) || Task.ignore(task) do
      {:ok, result} -> result
      {:exit, reason} -> not_compared(reason)
      nil -> {:error, :executor_timeout}
    end
  end

  defp not_compared(reason) do
    Logger.error("Code's comparison of a file ended without an answer: #{inspect(reason)}")
    {:error, :diff_unavailable}
  end

  defp compared(old, new, rel, limit, opts) do
    dir = Path.join(System.tmp_dir!(), "fermix-diff-" <> Protocol.id())

    with {:ok, exe} <- executable("diff", :diff_unavailable, opts), :ok <- File.mkdir(dir) do
      try do
        with :ok <- File.chmod(dir, 0o700),
             :ok <- File.write(Path.join(dir, "before"), old, [:exclusive]),
             :ok <- File.write(Path.join(dir, "after"), new, [:exclusive]) do
          compare_files(exe, dir, rel, limit)
        end
      after
        clean(File.rm(Path.join(dir, "before")))
        clean(File.rm(Path.join(dir, "after")))
        clean(File.rmdir(dir))
      end
    end
  end

  defp compare_files(exe, dir, rel, limit) do
    args = ["-u", "-L", "a/" <> rel, "-L", "b/" <> rel, "before", "after"]

    case CommandRunner.run(exe, args, options(dir, limit)) do
      {:ok, %{exit: n, stdout: bytes, truncated?: false}} when n in [0, 1] -> {:ok, bytes}
      {:ok, %{truncated?: true}} -> {:error, :file_too_large}
      {:error, {:timeout, _ms}} -> {:error, :executor_timeout}
      _ -> {:error, :diff_unavailable}
    end
  end

  defp clean(:ok), do: :removed
  defp clean({:error, :enoent}), do: :absent

  defp clean({:error, why}),
    do: Logger.error("A private comparison file was not removed: #{inspect(why)}")
end
