defmodule FermixTestSupport.LongLine do
  @moduledoc """
  Sends a local socket a line of megabytes that never ends, as a test of a line limit does.

  `:gen_tcp.send/2` returns as soon as the socket's driver holds the bytes, and the daemon reads
  them 8 KiB at a time. Sent whole, the wait for the answer is a wait for those hundreds of
  reads too, which a busy computer takes seconds for. A send that finds more than that waiting
  blocks until it was read, so of a line sent in pieces hardly any is left to read once the last
  send returns, and the answer to it is waited for alone.
  """

  @piece :binary.copy("x", 65_536)

  @doc "Sends `bytes` bytes without a line end. The daemon may close only once it has read them all."
  @spec send!(:gen_tcp.socket(), pos_integer()) :: :ok
  def send!(socket, bytes) when is_integer(bytes) and bytes > 0 do
    for _ <- 1..div(bytes, byte_size(@piece))//1, do: :ok = :gen_tcp.send(socket, @piece)
    :ok = :gen_tcp.send(socket, binary_part(@piece, 0, rem(bytes, byte_size(@piece))))
  end
end
