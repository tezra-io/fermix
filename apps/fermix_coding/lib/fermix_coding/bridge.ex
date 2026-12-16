defmodule FermixCoding.Bridge do
  @moduledoc "Single fd owner. Commands go to temporary, independently supervised providers."
  use GenServer

  alias FermixCoding.Boot
  alias FermixCoding.Session
  alias FermixCoding.Wire
  alias FermixCoding.Writer

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)
    port = Port.open({:fd, 0, 1}, [:binary, :eof, packet: 4])
    hello = Boot.hello()
    {:ok, writer} = Writer.start_link(port)
    GenServer.cast(writer, hello)
    {:ok, %{port: port, writer: writer, generation: hello["generation"], sessions: %{}}}
  end

  @impl true
  def handle_info({port, {:data, bytes}}, %{port: port, generation: gen} = state) do
    case Wire.decode(bytes) do
      {:ok, %{"generation" => ^gen, "id" => id} = request} when is_binary(id) ->
        route(state, request, id)

      _bad ->
        shutdown(state)
    end
  end

  def handle_info({:out, id, message}, state) do
    if Map.has_key?(state.sessions, id), do: reply(state, id, message), else: {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Enum.find(state.sessions, fn {_id, {_, watch}} -> watch == ref end) do
      {id, _} -> reply(state, id, %{"type" => "exit", "error" => "session_lost"})
      nil -> {:noreply, state}
    end
  end

  def handle_info({port, :eof}, %{port: port} = state), do: shutdown(state)
  def handle_info({:EXIT, port, _}, %{port: port} = state), do: shutdown(state)
  def handle_info({:EXIT, writer, _}, %{writer: writer} = state), do: shutdown(state)
  def handle_info(_other, state), do: {:noreply, state}

  defp route(state, %{"type" => "start", "spec" => spec}, id) when is_map(spec) do
    case DynamicSupervisor.start_child(FermixCoding.Sessions, {Session, {self(), id, spec}}) do
      {:ok, pid} ->
        sessions = Map.put(state.sessions, id, {pid, Process.monitor(pid)})
        {:noreply, %{state | sessions: sessions}}

      {:error, _} ->
        reply(state, id, %{"type" => "exit", "error" => "start_failed"})
    end
  end

  defp route(state, %{"type" => "shutdown"}, _id), do: shutdown(state)

  defp route(state, message, id) do
    case Map.fetch(state.sessions, id) do
      {:ok, {pid, _}} -> send(pid, {:control, message})
      :error -> :gone
    end

    {:noreply, state}
  end

  defp reply(state, id, message) do
    frame = Map.merge(message, %{"generation" => state.generation, "id" => id})

    GenServer.cast(state.writer, frame)
    {:noreply, retire(state, id, message)}
  end

  defp retire(state, id, %{"type" => "exit"}) do
    case Map.pop(state.sessions, id) do
      {nil, _} ->
        state

      {{_pid, ref}, sessions} ->
        Process.demonitor(ref, [:flush])
        %{state | sessions: sessions}
    end
  end

  defp retire(state, _id, _message), do: state

  @spec shutdown(map()) :: no_return()
  defp shutdown(state) do
    Enum.each(state.sessions, fn {_id, {pid, _}} ->
      DynamicSupervisor.terminate_child(FermixCoding.Sessions, pid)
    end)

    System.halt(0)
  end
end
