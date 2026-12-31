defmodule FermixCore.Coding.Executor.Watcher do
  @moduledoc """
  Native notifications are hints about files under an approved CLI profile.
  Only the provider session subdirectories are watched, and Claude Code's
  directory of live processes beside them (`live_dir`), where it keeps a small
  file for each one while it runs. A file there names no session to read: it
  says that who holds which session may have changed (`Shown.changed/2`). A
  missing listener is visible as unavailable and never starts an idle CLI poll.

  The listener is `fermix_watch` from `fermix_nif`, a small program of ours for
  each system: inotify on Linux, FSEvents on macOS. Both print the same lines:
  `!ready` once changes are reported, a file's path when it changed,
  `!overflow` when only a full scan finds what changed and, on Linux,
  `!limited` when some directories stay unwatched.
  """
  alias FermixCoding.Wire
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Harness.Identity
  alias FermixCore.Sandbox.PathPolicy

  @spec source(map(), keyword()) :: map()
  def source(s, opts \\ [])
  def source(%{dir: dir} = s, _) when is_binary(dir) and dir != "", do: s

  def source(%{vendor: vendor} = s, opts) when is_list(opts) do
    folder = Identity.profile_dir(vendor, opts)
    sessions = Harnesses.fetch!(vendor).profile().sessions
    dir = if sessions, do: Path.join(folder, sessions), else: folder
    s |> Map.put(:dir, dir) |> live(folder)
  end

  defp live(%{vendor: "claude"} = s, folder),
    do: Map.put(s, :live_dir, Path.join(folder, "sessions"))

  defp live(s, _folder), do: s

  @spec open(map()) :: {:ok, [port()]} | {:error, term()}
  def open(source) when is_map(source) do
    with {:ok, dirs} <- roots(directories(source)),
         [_ | _] = watched <- with_live(dirs, source),
         program = Application.app_dir(:fermix_nif, "priv/fermix_watch"),
         {:ok, exe, argv} <- Wire.command(program, watched),
         true <- File.regular?(program) do
      listen(exe, argv)
    else
      [] -> {:error, :no_session_directory}
      false -> {:error, :listener_unavailable}
      {:error, reason} -> {:error, reason}
    end
  end

  # Only the launch itself may fail this way: any other raise is a defect
  # the caller must see.
  defp listen(exe, argv) do
    opts = [
      :binary,
      :exit_status,
      :use_stdio,
      line: 8192,
      args: argv,
      env: Wire.environment(%{"LANG" => "C"})
    ]

    {:ok, [Port.open({:spawn_executable, exe}, opts)]}
  rescue
    e in [ArgumentError, ErlangError] -> {:error, {:listener, Exception.message(e)}}
  end

  @spec close([port()]) :: :ok
  def close(ports) when is_list(ports) do
    Enum.each(ports, fn port -> if Port.info(port), do: Port.close(port) end)
  end

  @spec hint(map(), String.t()) ::
          {:ok, String.t()} | :holds | :ready | :limited | :overflow | :ignore
  def hint(source, "!ready") when is_map(source), do: :ready
  def hint(source, "!limited") when is_map(source), do: :limited
  def hint(source, "!overflow") when is_map(source), do: :overflow

  def hint(source, path) when is_map(source) and is_binary(path) do
    if live_file?(source, path), do: :holds, else: check(source, path)
  end

  # The file may be gone by now, as its process is: its directory places it.
  defp live_file?(%{live_dir: root}, path) do
    with true <- String.valid?(path) and String.ends_with?(path, ".json"),
         {:ok, dir} <- PathPolicy.resolve_links(Path.dirname(path)),
         {:ok, live} <- PathPolicy.resolve_links(root) do
      dir == live
    else
      _ -> false
    end
  end

  defp live_file?(_source, _path), do: false

  @spec check(map(), String.t()) :: {:ok, String.t()} | :ignore
  def check(source, path) when is_map(source) and is_binary(path) do
    with true <- String.valid?(path) and String.ends_with?(path, ".jsonl"),
         {:ok, actual} <- PathPolicy.resolve_links(path),
         true <- Enum.any?(directories(source), &under?(actual, &1)) do
      {:ok, actual}
    else
      _ -> :ignore
    end
  end

  defp under?(file, root) do
    with {:ok, %{type: :directory}} <- File.lstat(root),
         {:ok, dir} <- PathPolicy.resolve_links(root) do
      String.starts_with?(file, dir <> "/")
    else
      _ -> false
    end
  end

  defp roots(dirs) do
    Enum.reduce_while(dirs, {:ok, []}, fn root, {:ok, paths} = prior ->
      case File.lstat(root) do
        {:ok, %{type: :directory}} -> {:cont, {:ok, [root | paths]}}
        {:error, :enoent} -> {:cont, prior}
        _ -> {:halt, {:error, :invalid_watch_root}}
      end
    end)
  end

  defp directories(%{vendor: "claude", dir: dir}), do: [dir]

  defp directories(%{vendor: "codex", dir: dir}),
    do: Enum.map(["sessions", "archived_sessions"], &Path.join(dir, &1))

  # A profile without that directory, or with something else in its place, is
  # watched for its sessions alone.
  defp with_live([_ | _] = dirs, %{live_dir: live}) do
    case File.lstat(live) do
      {:ok, %{type: :directory}} -> dirs ++ [live]
      _ -> dirs
    end
  end

  defp with_live(dirs, _source), do: dirs
end
