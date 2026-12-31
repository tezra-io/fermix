defmodule FermixCore.Coding.Executor.SessionFile do
  @moduledoc """
  A file that holds one session, for a harness that keeps its sessions in files.
  """
  @filename ~r/\A[0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}\.jsonl\z/

  @doc "Whether `name` is a session's ID with `.jsonl` after it."
  @spec name?(String.t()) :: boolean()
  def name?(name) when is_binary(name), do: Regex.match?(@filename, name)

  @doc """
  The mark a file has as it is: another one means that it was written since. The stat is
  one taken with `time: :posix`.
  """
  @spec stamp(File.Stat.t()) :: String.t()
  def stamp(%File.Stat{} = stat), do: "#{stat.inode}:#{stat.size}:#{stat.mtime}"
end
