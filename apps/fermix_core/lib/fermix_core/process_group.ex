defmodule FermixCore.ProcessGroup do
  @moduledoc """
  The single home for the command-sweep signal policy.

  Wraps `FermixNif.kill_pgid/2` — a `kill(-pgid, signal)` syscall shim — and
  `FermixNif.kill_tree/1` with the one policy the sweep needs: `:esrch` (no
  such group) is the expected, silent success of a sweep over an empty group;
  any other errno is logged at error level. A sweep must never crash its host
  (`CommandHost`, the one-shot `CommandRunner` caller or the coding worker's
  manager) for what the system answers, so it always returns `:ok`. Naming a
  group no sweep may touch, such as the engine's own, raises.

  The NIF stays policy-free (it maps errno to atoms and nothing more); the
  ESRCH-silent rule lives here.
  """

  require Logger

  @doc """
  Signals the process group `pgid` with `signal` (`:sigterm` or `:sigkill`).

  Always returns `:ok`. `:esrch` is silent success (an empty group is the
  common sweep outcome); any other errno is logged and swallowed so the sweep
  cannot crash the process that runs it.
  """
  @spec signal(pos_integer(), :sigterm | :sigkill) :: :ok
  def signal(pgid, signal)
      when is_integer(pgid) and pgid > 0 and signal in [:sigterm, :sigkill] do
    pgid |> FermixNif.kill_pgid(signal) |> swept(pgid, signal)
  end

  @doc """
  Kills the process group `pgid` and every group its processes started, as a
  coding CLI starts one for each command it runs. Answers as `signal/2` does.
  """
  @spec kill_tree(pos_integer()) :: :ok
  def kill_tree(pgid) when is_integer(pgid) and pgid > 1,
    do: pgid |> FermixNif.kill_tree() |> swept(pgid, :kill_tree)

  defp swept(:ok, _pgid, _sweep), do: :ok
  defp swept({:error, :esrch}, _pgid, _sweep), do: :ok

  defp swept({:error, reason}, pgid, sweep) do
    Logger.error("process-group sweep #{sweep} of pgid #{pgid} failed: #{inspect(reason)}")
  end
end
