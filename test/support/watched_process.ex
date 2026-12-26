defmodule FermixTestSupport.WatchedProcess do
  @moduledoc """
  Watches a process before the test ends something it hangs on.

  `Process.monitor/1` only sends its request. When another process then ends the
  watched one, that end can arrive first, and the monitor answers `:noproc`
  instead of the reason. Here the reference comes back only once the watched
  process lists the test as watching it.
  """

  @doc "A monitor on `pid` that is in place, for a process the test expects alive."
  @spec monitor!(pid()) :: reference()
  def monitor!(pid) when is_pid(pid) do
    ref = Process.monitor(pid)

    case Process.info(pid, :monitored_by) do
      {:monitored_by, watchers} -> ref!(ref, self() in watchers, pid)
      nil -> raise "#{inspect(pid)} had ended before the test could watch it"
    end
  end

  defp ref!(ref, true, _pid), do: ref
  defp ref!(_ref, false, pid), do: raise("#{inspect(pid)} does not list the test as watching it")
end
