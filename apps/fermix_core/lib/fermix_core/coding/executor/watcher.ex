defmodule FermixCore.Coding.Executor.Watcher do
  @moduledoc """
  Native notifications are hints about files under an approved CLI profile.
  Only the provider session subdirectories are watched. A missing listener
  is visible as unavailable and never starts an idle CLI poll.
  """
  alias FermixCoding.Wire
  alias FermixCore.Harness.Identity
  alias FermixCore.Sandbox.PathPolicy

  # The flags the Mac listener prints when FSEvents could not name every
  # change (`FSEVENTSBITS` in its common.h): only a full scan finds the rest.
  @missed ~w(mustscansubdirs userdropped kerneldropped rootchanged)

  @spec source(map(), keyword()) :: map()
  def source(s, opts \\ [])
  def source(%{dir: dir} = s, _) when is_binary(dir) and dir != "", do: s

  def source(%{vendor: vendor} = s, opts) when vendor in ["codex", "claude"] and is_list(opts) do
    profile = Identity.profile_dir(vendor, opts)
    dir = if vendor == "claude", do: Path.join(profile, "projects"), else: profile
    Map.put(s, :dir, dir)
  end

  @spec open(map()) :: {:ok, [port()]} | {:error, term()}
  def open(source) when is_map(source) do
    with {:ok, dirs} <- roots(directories(source)),
         {:ok, program, args} <- listener(:os.type(), dirs),
         {:ok, exe, argv} <- Wire.command(program, args),
         true <- File.regular?(program) do
      listen(exe, argv)
    else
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

  @spec hint(map(), String.t()) :: {:ok, String.t()} | :ready | :limited | :overflow | :ignore
  def hint(source, "!ready") when is_map(source), do: :ready
  def hint(source, "!limited") when is_map(source), do: :limited
  def hint(source, "!overflow") when is_map(source), do: :overflow

  def hint(source, line) when is_map(source) and is_binary(line) do
    case :binary.split(line, "\t", [:global]) do
      [_id, flags, path] ->
        if String.contains?(flags, @missed),
          do: :overflow,
          else: check(source, path)

      [path] ->
        check(source, path)

      _ ->
        :ignore
    end
  end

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

  defp listener(_, []), do: {:error, :no_session_directory}

  defp listener({:unix, :darwin}, dirs) do
    {:ok, Application.app_dir(:file_system, "priv/mac_listener"), ["--latency=0.25", "-F" | dirs]}
  end

  defp listener({:unix, :linux}, dirs),
    do: {:ok, Application.app_dir(:fermix_nif, "priv/fermix_watch"), dirs}

  defp listener(_os, _dirs), do: {:error, :unsupported_platform}
end
