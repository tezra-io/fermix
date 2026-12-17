defmodule FermixCore.Coding.RestartGuard do
  @moduledoc """
  Own one optional coding subsystem. The linked OTP supervisor handles
  ordinary failures. An exhausted restart budget delays its next start
  locally instead of restarting the home or dropping Code for this boot.
  Only infrastructure is restarted. A paid turn is never a child spec here.
  """
  use GenServer
  require Logger

  @cooldown_ms 60_000

  @spec start_link({module(), keyword()}) :: GenServer.on_start()
  def start_link({module, opts}) when is_atom(module) and is_list(opts),
    do: GenServer.start_link(__MODULE__, {module, opts})

  @impl true
  def init(target) do
    Process.flag(:trap_exit, true)
    {:ok, start(target)}
  end

  @impl true
  def handle_info({:EXIT, child, reason}, %{child: child} = state) when is_pid(child),
    do: {:noreply, pause(state.target, reason)}

  def handle_info({:retry, token}, %{retry: token} = state) when is_reference(token),
    do: {:noreply, start(state.target)}

  def handle_info(_, state), do: {:noreply, state}

  defp start({module, opts} = target) do
    case module.start_link(opts) do
      {:ok, child} -> %{target: target, child: child}
      {:error, reason} -> pause(target, reason)
    end
  end

  defp pause({module, _} = target, reason) do
    Logger.error(
      "Pausing #{inspect(module)} after a coding infrastructure failure: #{inspect(reason, limit: 4)}"
    )

    token = make_ref()
    Process.send_after(self(), {:retry, token}, @cooldown_ms)
    %{target: target, retry: token}
  end

  @impl true
  def terminate(_, %{child: child}) do
    if Process.alive?(child), do: Supervisor.stop(child, :shutdown)
    :ok
  end

  def terminate(_, _), do: :ok
end
