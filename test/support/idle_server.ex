defmodule FermixTestSupport.IdleServer do
  @moduledoc """
  Whether a GenServer that serves calls waits where a call can reach it.

  One that waits inside a callback, as in a timed `accept` or `receive`, answers no call
  until that wait ends (docs/lessons.md, *A GenServer that blocks answers no call*). How
  long its calls take shows that only on a computer with nothing else to do. Where it
  waits shows it on any.
  """

  @looks 10_000

  @doc """
  Returns once `server` waits for its next message, and raises where it waits inside a
  callback instead. Call it when nothing is on its way to the server.
  """
  @spec assert_idle!(GenServer.server()) :: :ok
  def assert_idle!(server) do
    pid = GenServer.whereis(server)
    true = is_pid(pid)
    look(pid, @looks)
  end

  defp look(pid, 0), do: raise("#{inspect(pid)} was at work at each of #{@looks} looks")

  defp look(pid, left) do
    case Process.info(pid, [:status, :current_stacktrace]) do
      [status: :waiting, current_stacktrace: [{:gen_server, :loop, _, _} | _]] ->
        :ok

      [status: :waiting, current_stacktrace: stack] ->
        raise "#{inspect(pid)} waits inside a callback:\n" <> Exception.format_stacktrace(stack)

      [status: _at_work, current_stacktrace: _] ->
        :erlang.yield()
        look(pid, left - 1)

      nil ->
        raise "#{inspect(pid)} is not alive"
    end
  end
end
