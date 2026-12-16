defmodule FermixCore.Coding.Capacity do
  @moduledoc "One measured memory size for each engine boot, independent of free memory and load."
  @bytes_per_slot 2_147_483_648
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

  defp measure({:unix, :linux}) do
    case File.read("/proc/meminfo") do
      {:ok, data} -> parse(:linux, data)
      {:error, _} -> @error
    end
  end

  defp measure({:unix, :darwin}) do
    case System.cmd("/usr/sbin/sysctl", ["-n", "hw.memsize"], stderr_to_stdout: true) do
      {out, 0} -> parse(:macos, out)
      {_output, _code} -> @error
    end
  rescue
    ErlangError -> @error
  end

  defp measure(_os), do: @error
end
