defmodule FermixCoding.Writer do
  @moduledoc """
  The single outbound writer may suspend on OS pipe pressure. The fd owner
  keeps reading cancellation, credit and EOF. Each provider bounds bytes
  before enqueueing and recovers credit only when the engine acknowledges.
  """
  use GenServer
  alias FermixCoding.Wire

  @spec start_link(port()) :: GenServer.on_start()
  def start_link(port) when is_port(port), do: GenServer.start_link(__MODULE__, port)

  @impl true
  def init(port), do: {:ok, port}

  @impl true
  def handle_cast(frame, port) do
    case Wire.encode(frame) do
      {:ok, data} ->
        true = Port.command(port, data)
        {:noreply, port}

      {:error, reason} ->
        {:stop, reason, port}
    end
  rescue
    ArgumentError -> {:stop, :closed, port}
  end
end
