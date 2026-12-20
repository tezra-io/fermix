defmodule FermixCore.Realtime.SessionSupervisor do
  @moduledoc """
  Dynamic supervisor for local voice sessions, whichever engine owns them.

  The child module is the caller's (`:engine_module`, derived from the
  configured engine by `SessionControl.engine_module/1`) rather than a constant
  here, so one supervisor holds Realtime and Live sessions and the reload path
  drives both through `SessionControl`.
  """

  use DynamicSupervisor

  alias FermixCore.Realtime.SessionControl

  require Logger

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    DynamicSupervisor.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(_opts), do: DynamicSupervisor.init(strategy: :one_for_one)

  @doc """
  Starts one voice session under `opts[:engine_module]`.

  The engine is required, never defaulted: a session started under the wrong
  engine would speak the wrong provider wire, and guessing it here would hide
  which engine a call actually ran on.
  """
  @spec start_session(GenServer.server(), keyword()) :: DynamicSupervisor.on_start_child()
  def start_session(server \\ __MODULE__, opts) when is_list(opts) do
    engine_module = Keyword.fetch!(opts, :engine_module)
    DynamicSupervisor.start_child(server, {engine_module, opts})
  end

  @spec active_sessions(GenServer.server()) :: non_neg_integer()
  def active_sessions(server \\ __MODULE__) do
    server
    |> DynamicSupervisor.count_children()
    |> Map.get(:active, 0)
  rescue
    _error -> 0
  end

  @doc """
  Computer Use's settings may have changed (`Setup.ConfigStore` applied
  them): every task-engine call is told (`SessionControl.computer_use_changed/1`),
  so its window control reads them again. A Realtime session has no window
  control and is not told. With no supervisor running there is no call to
  tell, and a supervisor that goes down as it is asked took its calls with
  it: that is logged and answered `:ok`, so the save that pushed goes on.
  """
  @spec computer_use_changed(GenServer.server()) :: :ok
  def computer_use_changed(server \\ __MODULE__) do
    case GenServer.whereis(server) do
      nil -> :ok
      pid -> pid |> DynamicSupervisor.which_children() |> Enum.each(&tell_computer_use/1)
    end
  catch
    :exit, reason ->
      Logger.warning(
        "realtime: no call to tell about Computer Use, the session supervisor exited: " <>
          inspect(reason)
      )
  end

  defp tell_computer_use({_id, pid, :worker, modules}) when is_pid(pid) and is_list(modules) do
    if Enum.any?(modules, &SessionControl.task_engine?/1),
      do: SessionControl.computer_use_changed(pid),
      else: :ok
  end

  # A child starting or restarting has no process to tell yet.
  defp tell_computer_use(_child), do: :ok

  @spec reload_sessions(GenServer.server()) ::
          {:ok, %{active: non_neg_integer(), reloaded: non_neg_integer(), failed: [term()]}}
          | {:error, term()}
  def reload_sessions(server \\ __MODULE__) do
    server
    |> DynamicSupervisor.which_children()
    |> Enum.map(&reload_child/1)
    |> summarize_reloads()
  catch
    :exit, reason -> {:error, reason}
  end

  defp reload_child({_id, pid, :worker, _modules}) when is_pid(pid) do
    case SessionControl.reload_runtime(pid) do
      {:ok, summary} -> {:ok, summary}
      {:error, reason} -> {:error, reason}
    end
  end

  defp reload_child(_child), do: {:error, :invalid_realtime_session_child}

  defp summarize_reloads(results) do
    failures =
      results
      |> Enum.filter(&match?({:error, _reason}, &1))
      |> Enum.map(fn {:error, reason} -> reason end)

    summary = %{
      active: length(results),
      reloaded: length(results) - length(failures),
      failed: failures
    }

    if failures == [] do
      {:ok, summary}
    else
      {:error, {:realtime_reload_failed, summary}}
    end
  end
end
