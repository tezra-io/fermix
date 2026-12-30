defmodule FermixCore.Coding.Executor.Capacity do
  @moduledoc "One measured memory size for each engine boot, independent of free memory and load."
  alias FermixCore.CommandRunner

  @bytes_per_slot 2_147_483_648
  @sysctl "/usr/sbin/sysctl"
  @sysctl_timeout_ms 5_000
  @error {:error, :code_capacity_unavailable}
  @type measurement :: {:ok, pos_integer()} | {:error, :code_capacity_unavailable}

  @spec remember() :: :ok
  def remember do
    :persistent_term.put(__MODULE__, measure(:os.type()))
  end

  @spec total() :: pos_integer() | nil
  def total do
    case :persistent_term.get(__MODULE__, @error) do
      {:ok, bytes} -> bytes
      @error -> nil
    end
  end

  @spec limit(term()) :: measurement()
  def limit(bytes) when is_integer(bytes) and bytes > 0,
    do: {:ok, max(1, div(bytes, @bytes_per_slot))}

  def limit(_invalid), do: @error

  @spec facts(term()) :: map()
  def facts(bytes) do
    case limit(bytes) do
      {:ok, slots} -> %{total_memory_bytes: bytes, code_session_limit: slots}
      @error -> %{code_capacity_error: :code_capacity_unavailable}
    end
  end

  @spec parse(:linux | :macos, String.t()) :: measurement()
  def parse(:linux, content) when is_binary(content) do
    case Regex.run(~r/^MemTotal:[ \t]+([0-9]+)[ \t]+kB$/m, content) do
      [_, number] -> bytes(number, 1024)
      _ -> @error
    end
  end

  def parse(:macos, content) when is_binary(content), do: bytes(String.trim(content), 1)

  defp bytes(value, scale) do
    case Integer.parse(value) do
      {n, ""} when n > 0 -> {:ok, n * scale}
      _ -> @error
    end
  end

  @doc """
  Linux can report the host RAM to an isolated service. Apply all visible
  hard limits from the service's memory hierarchy once at engine boot.
  Free RAM, usage, swap and the soft throttle never affect this value.
  """
  @spec linux((String.t() -> {:ok, binary()} | {:error, term()})) :: measurement()
  def linux(read) when is_function(read, 1) do
    with {:ok, info} <- read.("/proc/meminfo"),
         {:ok, total} <- parse(:linux, info),
         {:ok, group} <- controller(read.("/proc/self/cgroup")) do
      constrain(group, total, read)
    else
      _ -> @error
    end
  end

  defp controller({:error, :enoent}), do: {:ok, :none}

  defp controller({:ok, text}) do
    v1 = ~r/^\d+:(?:[^,:\n]+,)*memory(?:,[^,:\n]+)*:(\/[^\n]*)$/m
    v2 = ~r/^0::(\/[^\n]*)$/m

    cond do
      match = Regex.run(v1, text) -> {:ok, {"cgroup", List.last(match), "memory.limit_in_bytes"}}
      match = Regex.run(v2, text) -> {:ok, {"cgroup2", List.last(match), "memory.max"}}
      true -> {:ok, :none}
    end
  end

  defp controller(_), do: @error

  defp constrain(:none, total, _), do: {:ok, total}

  defp constrain({kind, group, file}, total, read) do
    with true <- ".." not in String.split(group, "/"),
         {:ok, mounts} <- read.("/proc/self/mountinfo"),
         {root, point} <- mount(mounts, kind),
         relative = Path.relative_to(group, root),
         parts = Path.split(relative),
         true <- length(parts) <= 64 and Path.type(relative) == :relative and ".." not in parts do
      paths = [point | Enum.scan(Enum.reject(parts, &(&1 == ".")), point, &Path.join(&2, &1))]

      Enum.reduce_while(paths, {:ok, total}, fn path, acc ->
        bound(read.(Path.join(path, file)), acc)
      end)
    else
      _ -> @error
    end
  end

  defp mount(mounts, kind) do
    Enum.find_value(String.split(mounts, "\n"), fn line ->
      parts = String.split(line, " - ", parts: 2)
      mount_entry(parts, kind)
    end)
  end

  defp mount_entry([prefix, fs], kind) do
    with [^kind, _, opts | _] <- String.split(fs, " "),
         true <- kind == "cgroup2" or "memory" in String.split(opts, ","),
         [_, _, _, "/" <> _ = root, "/" <> _ = point | _] <- String.split(prefix, " ") do
      {root, point}
    else
      _ -> nil
    end
  end

  defp mount_entry(_, _), do: nil

  # At the root of an unrestricted hierarchy there is no memory.max.
  defp bound({:error, :enoent}, acc), do: {:cont, acc}

  defp bound({:ok, text}, {:ok, total}) do
    case String.trim(text) do
      "max" -> {:cont, {:ok, total}}
      value -> finite_bound(bytes(value, 1), total)
    end
  end

  defp bound(_, _), do: {:halt, @error}

  defp finite_bound({:ok, n}, total), do: {:cont, {:ok, min(n, total)}}
  defp finite_bound(@error, _), do: {:halt, @error}

  @doc """
  macOS reports the machine's RAM through `sysctl`, run once at engine boot
  through the command runner's one-shot path (the supervised command host
  starts later), bounded by a timeout.
  """
  @spec macos((String.t(), [String.t()], CommandRunner.opts() ->
                 {:ok, CommandRunner.result()} | {:error, term()})) :: measurement()
  def macos(run) when is_function(run, 3) do
    opts = [timeout_ms: @sysctl_timeout_ms, supervised: false, stderr: :discard]

    case run.(@sysctl, ["-n", "hw.memsize"], opts) do
      {:ok, %{exit: 0, stdout: out}} -> parse(:macos, out)
      _failed -> @error
    end
  end

  defp measure({:unix, :linux}), do: linux(&File.read/1)
  defp measure({:unix, :darwin}), do: macos(&CommandRunner.run/3)
  defp measure(_os), do: @error
end
