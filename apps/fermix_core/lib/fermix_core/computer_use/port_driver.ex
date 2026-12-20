defmodule FermixCore.ComputerUse.PortDriver do
  @moduledoc """
  The production computer-use `Driver`: a thin fermix adapter over
  `Compux.PortDriver` (the crash-isolated Rust sidecar, reached through
  `Compux.Transport`).

  compux owns the MECHANISM — the Port, the framing, request ids, generations,
  one absolute deadline per request, and the `hello` handshake that refuses a
  sidecar whose wire version is not this build's (`{:protocol_mismatch, …}` from
  `start/1`). This adapter adds exactly one piece of fermix POLICY: a
  sidecar-action timeout is surfaced through the centralized `Timeouts.expired/3`
  (correlated by `:session_id`) and returns the
  `{:error, {:timeout, :cu_sidecar_action, ms}}` shape the `Session`
  poison-resets on. compux itself stays policy-free and only reports
  `{:error, {:timeout, ms}}`.

  A request also names the turn that asked (`ComputerDriver.with_turn/2`),
  which the session has already read and which is no action's field, so it is
  left off the wire: the helper would refuse it as `unknown_field`.

  A request may carry what is left of its caller's deadline (`budget_key/0`,
  a window-control task's, M119 section 05): the wait for the helper is then
  the shorter of that and the configured one, and the key, too, is left off
  the wire. compux turns the wait into the request's own `deadline_ms`. A
  wait the budget ended is the caller's limit, not the helper's, so it is
  named `:cu_task_budget` and never read as a wedge; a wait the driver's own
  timeout ended stays `:cu_sidecar_action`. The helper may still answer the
  lapsed request: that frame names a request that has ended, and the
  transport drops it by its id, so it never answers the next request.

  `control/2` passes straight through: the transport admits a control whatever is
  in flight, which is what lets `Session` confirm a Pause while its `ActionWorker`
  is blocked inside an action.

  The state is opaque — it holds the transport's pid, not a Port — plus the
  `:session_id` this adapter needs for correlation. The sidecar's death reaches
  the process that called `start/1` as `{:compux_sidecar_exit, transport, status}`,
  or the process `:owner` names (the screen's seat, which starts its helper
  in a process of its own).
  """

  @behaviour Compux.Driver

  alias FermixCore.ComputerUse.ComputerDriver
  alias FermixCore.Timeouts

  @impl true
  def start(opts) do
    path = Keyword.fetch!(opts, :binary_path)

    compux_opts =
      [
        binary_path: path,
        timeout: Keyword.get(opts, :timeout, Timeouts.cu_sidecar_action()),
        args: Keyword.get(opts, :args, []),
        env: Keyword.get(opts, :env, [])
      ] ++ Keyword.take(opts, [:owner])

    with {:ok, cstate} <- Compux.PortDriver.start(compux_opts) do
      {:ok, Map.put(cstate, :session_id, Keyword.get(opts, :session_id))}
    end
  end

  @budget_key "fermix_budget_ms"

  @doc "The request key a caller's remaining time rides under (the moduledoc)."
  @spec budget_key() :: String.t()
  def budget_key, do: @budget_key

  @impl true
  def execute(state, request) when is_map(request) do
    {budget, request} = Map.pop(request, @budget_key)
    request = Map.delete(request, ComputerDriver.turn_key())

    {name, bounded} = within(state, budget)

    case Compux.PortDriver.execute(bounded, request) do
      {:error, {:timeout, ms}} -> Timeouts.expired(name, ms, %{session_id: state.session_id})
      other -> other
    end
  end

  # Which wait ends first names the timeout: the caller's budget, or the
  # driver's own.
  defp within(state, nil), do: {:cu_sidecar_action, state}

  defp within(%{timeout: timeout} = state, budget)
       when is_integer(budget) and budget > 0 and budget < timeout,
       do: {:cu_task_budget, %{state | timeout: budget}}

  defp within(state, budget) when is_integer(budget) and budget > 0,
    do: {:cu_sidecar_action, state}

  @impl true
  def control(state, action) when action in [:pause, :resume, :release],
    do: Compux.PortDriver.control(state, action)

  @impl true
  def stop(state), do: Compux.PortDriver.stop(state)
end
