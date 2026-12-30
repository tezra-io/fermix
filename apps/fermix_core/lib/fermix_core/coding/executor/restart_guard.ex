defmodule FermixCore.Coding.Executor.RestartGuard do
  @moduledoc """
  Own one optional coding subsystem. The linked OTP supervisor handles
  ordinary failures. An exhausted restart budget delays its next start
  locally instead of restarting the home: it is tried again once a minute,
  at most 30 times, then it stays stopped until the engine restarts.
  A start ends the failure only once the subsystem has stayed up for a
  minute; one that starts and fails again before that (its store failing
  in `handle_continue`, say) counts as one more retry.
  One failure is logged when it starts and once when it ends, whether the
  subsystem runs again or the retries run out.
  Only infrastructure is restarted. A paid turn is never a child spec here.
  """
  use GenServer
  require Logger

  @cooldown_ms 60_000
  @max_retries 30

  @spec start_link({module(), keyword()}) :: GenServer.on_start()
  def start_link({module, opts}) when is_atom(module) and is_list(opts),
    do: GenServer.start_link(__MODULE__, {module, opts})

  @impl true
  def init(target) do
    Process.flag(:trap_exit, true)
    {:ok, start(target, 0)}
  end

  @impl true
  def handle_info({:EXIT, child, reason}, %{child: child} = state) when is_pid(child),
    do: {:noreply, failed(state.target, reason, state.retries)}

  def handle_info({:retry, token}, %{retry: token} = state) when is_reference(token),
    do: {:noreply, start(state.target, state.retries)}

  def handle_info({:settled, token}, %{settle: token} = state) when is_reference(token) do
    :ok = recovered(state.target, state.retries)
    {:noreply, %{state | retries: 0}}
  end

  def handle_info(_, state), do: {:noreply, state}

  # `retries` counts the starts tried since this failure began; 0 is none.
  # It is kept while a started child has not yet stayed up a cooldown.
  defp start({module, opts} = target, retries) do
    case module.start_link(opts) do
      {:ok, child} ->
        token = make_ref()
        Process.send_after(self(), {:settled, token}, @cooldown_ms)
        %{target: target, child: child, retries: retries, settle: token}

      {:error, reason} ->
        failed(target, reason, retries)
    end
  end

  defp recovered(_target, 0), do: :ok

  defp recovered({module, _opts}, retries) do
    Logger.warning("#{inspect(module)} is running again after #{retries} retries")
  end

  defp failed({module, _} = target, reason, 0) do
    Logger.error(
      "Pausing #{inspect(module)} after a coding infrastructure failure: #{inspect(reason, limit: 4)}; " <>
        "trying again every minute, at most #{@max_retries} times"
    )

    pause(target, 1)
  end

  defp failed({module, _} = target, reason, @max_retries) do
    Logger.error(
      "#{inspect(module)} failed #{@max_retries} retries, last with #{inspect(reason, limit: 4)}; " <>
        "it stays stopped until the engine restarts"
    )

    %{target: target, stopped: reason}
  end

  defp failed(target, _reason, retries), do: pause(target, retries + 1)

  defp pause(target, retries) do
    token = make_ref()
    Process.send_after(self(), {:retry, token}, @cooldown_ms)
    %{target: target, retry: token, retries: retries}
  end

  @impl true
  def terminate(_, %{child: child}) do
    if Process.alive?(child), do: Supervisor.stop(child, :shutdown)
    :ok
  end

  def terminate(_, _), do: :ok
end
