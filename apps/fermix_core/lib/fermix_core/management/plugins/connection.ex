defmodule FermixCore.Management.Plugins.Connection do
  @moduledoc """
  What the daemon runs for a plugin, looked at again: a hosted plugin's
  connection, or the helper program of a local one. `plugins.check.start` asks
  it after the plugin's own health check.

  A check is the owner saying "try again", so one that ended, or never ran, is
  started anew from the plugin's spec as it stands now, as a check of an
  operator's own server is (`Management.McpServers`), and one that is starting
  is waited for. A folder put back or a service that is up again is then found
  by the check itself, with no switch to turn off and on.

  A program that exits is started again by its subtree a few times
  (`MCP.Supervisor`), each start a generation of its own in `RuntimeStatus`. An
  end is therefore answered with the entry that recorded it, never with a
  second read of the table, which may already hold the next start.
  """

  alias FermixCore.Auth.Redaction
  alias FermixCore.Capabilities.MCP.RuntimeStatus
  alias FermixCore.Capabilities.MCP.Supervisor, as: McpSupervisor
  alias FermixCore.Plugins.Dist.McpSource
  alias FermixCore.Plugins.Plugin
  alias FermixCore.Plugins.Status

  require Logger

  # Within the check's job budget, 30 s, which its health check comes out of too.
  @wait_ms 25_000

  # A start, the three times its subtree starts it again, and one change from
  # outside while the check waits.
  @max_generations 5

  @typedoc """
  Why there is nothing to use: it ended (with its entry), it is still starting
  when the wait is over, it could not be started, or it was turned off
  meanwhile.
  """
  @type failure :: {:ended, RuntimeStatus.entry()} | :starting | :not_started | :turned_off

  @doc """
  `:ok` once what the daemon runs for `plugin` is ready, and at once for a
  plugin it runs nothing for. Seams: `:mcp_supervisor`, `:runtime_status`,
  `:probe` and `:connection_wait_ms`.
  """
  @spec settle(Plugin.t(), keyword()) :: :ok | {:error, failure()}
  def settle(%Plugin{} = plugin, opts \\ []) when is_list(opts) do
    if runs?(plugin), do: connect({:plugin, plugin.name}, opts), else: :ok
  end

  # An http plugin runs inside Fermix, and a helper its own setting switches
  # off is not run.
  defp runs?(%Plugin{runtime: runtime} = plugin),
    do: is_map(runtime) and Status.runtime_setting_satisfied?(plugin)

  defp connect(source_id, opts) do
    deadline = now_ms() + Keyword.get(opts, :connection_wait_ms, @wait_ms)

    with :ok <- running(source_id, opts) do
      await(source_id, deadline, @max_generations, opts)
    end
  end

  defp running(source_id, opts) do
    if running?(source_id, opts), do: :ok, else: start(source_id, opts)
  end

  defp running?(source_id, opts) do
    supervisor(opts).subtree_alive?(source_id) and
      match?(
        {:ok, %{status: status}} when status in [:connecting, :ready],
        fetch(source_id, opts)
      )
  end

  defp start({:plugin, name} = source_id, opts) do
    with {:ok, spec} <- McpSource.server_spec(name, Keyword.take(opts, [:probe])),
         {:ok, _pid} <- supervisor(opts).restart_server(source_id, spec) do
      :ok
    else
      {:error, reason} ->
        Logger.error("plugin check: #{name} did not start: #{Redaction.format(reason)}")
        {:error, :not_started}
    end
  end

  defp await(_source_id, _deadline, 0, _opts), do: {:error, :starting}

  defp await(source_id, deadline, generations, opts) do
    case fetch(source_id, opts) do
      {:ok, %{status: :ready}} ->
        :ok

      {:ok, %{status: :connecting, generation: generation}} ->
        source_id
        |> outcome(generation, deadline, opts)
        |> settled(source_id, deadline, generations, opts)

      {:ok, ended} ->
        {:error, {:ended, ended}}

      :error ->
        {:error, :turned_off}
    end
  end

  defp outcome(source_id, generation, deadline, opts) do
    left_ms = max(deadline - now_ms(), 1)
    RuntimeStatus.await(runtime_status(opts), source_id, generation, left_ms)
  end

  defp settled({:ok, :ready}, _source_id, _deadline, _generations, _opts), do: :ok

  defp settled({:error, :timeout}, _source_id, _deadline, _generations, _opts),
    do: {:error, :starting}

  # It ended, was started again, or was turned off: the table says which.
  defp settled({:error, _changed}, source_id, deadline, generations, opts),
    do: await(source_id, deadline, generations - 1, opts)

  defp fetch(source_id, opts), do: RuntimeStatus.fetch(runtime_status(opts), source_id)

  defp supervisor(opts), do: Keyword.get(opts, :mcp_supervisor, McpSupervisor)
  defp runtime_status(opts), do: Keyword.get(opts, :runtime_status, RuntimeStatus)
  defp now_ms, do: System.monotonic_time(:millisecond)
end
