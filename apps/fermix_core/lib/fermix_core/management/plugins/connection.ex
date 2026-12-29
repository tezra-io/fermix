defmodule FermixCore.Management.Plugins.Connection do
  @moduledoc """
  What the daemon runs for a plugin, looked at again: a hosted plugin's
  connection, or the helper program of a local one. A plugin's check asks it
  after the plugin's own health check.

  A check is the owner saying "try again", so one that ended, or never ran, is
  started anew from what the configuration says now, as a check of an
  operator's own server is (`Management.McpServers`), and one that is starting
  is waited for. A folder put back or a service that is up again is then found
  by the check itself, with no switch to turn off and on. Two ends are answered
  as they stand instead: a refused key, which would be refused again and can
  lock the account it opens, and a service that asked for fewer requests, until
  it has had its minute.

  A program that exits is started again by its subtree a few times
  (`MCP.Supervisor`), each start a generation of its own in `RuntimeStatus`. An
  end is therefore the answer only once nothing starts it again, and then it is
  the entry that recorded it.
  """

  alias FermixCore.Auth.Redaction
  alias FermixCore.Capabilities.MCP.RuntimeStatus
  alias FermixCore.Capabilities.MCP.Supervisor, as: McpSupervisor
  alias FermixCore.Management.Jobs
  alias FermixCore.Plugins.Config
  alias FermixCore.Plugins.Plugin
  alias FermixCore.Plugins.Status

  require Logger

  # What the health check before it may spend of the job's own budget.
  @health_check_ms 10_000

  # A start, the three times its subtree starts it again and one change from
  # outside, each looked at twice: while it connects and once it ended.
  @max_looks 10

  # How long an end waits for the start that follows it: the subtree's own
  # comes at once, a changed setting's once the old program is gone.
  @next_start_ms 5_000
  @poll_ms 50

  @rate_limit_rest_ms 60_000

  @typedoc """
  Why there is nothing to use: it ended (with its entry), it is still starting
  when the wait is over, it could not be started, or it was turned off
  meanwhile.
  """
  @type failure :: {:ended, RuntimeStatus.entry()} | :starting | :not_started | :turned_off

  @doc """
  `:ok` once what the daemon runs for `plugin` is ready, and at once for a
  plugin it runs nothing for. Seams: `:mcp_supervisor`, `:runtime_status`,
  `:connection_wait_ms`, `:next_start_ms` and `:clock`, the system time in
  milliseconds.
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
    deadline = now_ms() + Keyword.get_lazy(opts, :connection_wait_ms, &wait_ms/0)

    with :ok <- running(source_id, opts) do
      await(source_id, deadline, @max_looks, opts)
    end
  end

  defp wait_ms, do: Jobs.budget_ms(:plugin_check) - @health_check_ms

  defp running(source_id, opts) do
    alive? = supervisor(opts).subtree_alive?(source_id)

    case fetch(source_id, opts) do
      {:ok, %{status: status}} when alive? and status in [:connecting, :ready] -> :ok
      {:ok, entry} -> start_after(entry, source_id, opts)
      :error -> start(source_id, opts)
    end
  end

  defp start_after(entry, source_id, opts) do
    if held_back?(entry, opts), do: {:error, {:ended, entry}}, else: start(source_id, opts)
  end

  defp held_back?(%{status: :reauthorization_required}, _opts), do: true

  defp held_back?(%{detail: :rate_limited, updated_at: at}, opts) do
    clock = Keyword.get(opts, :clock, fn -> System.system_time(:millisecond) end)
    clock.() - at < @rate_limit_rest_ms
  end

  defp held_back?(_entry, _opts), do: false

  defp start({:plugin, name} = source_id, opts) do
    case supervisor(opts).restart_server(source_id) do
      {:ok, _pid} -> :ok
      {:error, reason} -> {:error, not_started(name, reason)}
    end
  end

  # No spec means the plugin was turned off since its health check, or that its
  # spec cannot be built, which the log then says why.
  defp not_started(name, reason) do
    if reason == :not_desired and name not in Config.enabled_plugins() do
      :turned_off
    else
      Logger.error("plugin check: #{name} did not start: #{Redaction.format(reason)}")
      :not_started
    end
  end

  defp await(_source_id, _deadline, 0, _opts), do: {:error, :starting}

  defp await(source_id, deadline, looks, opts) do
    case fetch(source_id, opts) do
      {:ok, %{status: :ready}} ->
        :ok

      {:ok, %{status: :connecting, generation: generation}} ->
        source_id
        |> outcome(generation, deadline, opts)
        |> settled(source_id, deadline, looks, opts)

      {:ok, entry} ->
        ended(entry, source_id, deadline, looks, opts)

      :error ->
        {:error, :turned_off}
    end
  end

  defp outcome(source_id, generation, deadline, opts) do
    left_ms = max(deadline - now_ms(), 1)
    RuntimeStatus.await(runtime_status(opts), source_id, generation, left_ms)
  end

  defp settled({:ok, :ready}, _source_id, _deadline, _looks, _opts), do: :ok
  defp settled({:error, :timeout}, _source_id, _deadline, _looks, _opts), do: {:error, :starting}

  # It ended, was started again, or was turned off: the table says which.
  defp settled({:error, _changed}, source_id, deadline, looks, opts),
    do: await(source_id, deadline, looks - 1, opts)

  defp ended(entry, source_id, deadline, looks, opts) do
    until = min(deadline, now_ms() + Keyword.get(opts, :next_start_ms, @next_start_ms))

    if started_again?(entry, source_id, until, opts),
      do: await(source_id, deadline, looks - 1, opts),
      else: {:error, end_of(entry)}
  end

  # Fermix stopping it leaves `shutdown` behind and no start after it.
  defp end_of(%{detail: :shutdown}), do: :turned_off
  defp end_of(entry), do: {:ended, entry}

  # Asked until its time is over: no process says that nothing will start it.
  defp started_again?(entry, source_id, until, opts) do
    cond do
      replaced?(entry, source_id, opts) -> true
      final?(entry, source_id, opts) or now_ms() >= until -> false
      true -> ask_again(entry, source_id, until, opts)
    end
  end

  defp ask_again(entry, source_id, until, opts) do
    Process.sleep(@poll_ms)
    started_again?(entry, source_id, until, opts)
  end

  defp replaced?(%{generation: generation}, source_id, opts),
    do: not match?({:ok, %{generation: ^generation}}, fetch(source_id, opts))

  # A subtree that is gone starts nothing again. One Fermix stopped may be on
  # its way back with a changed setting, so its absence says nothing yet.
  defp final?(%{detail: :shutdown}, _source_id, _opts), do: false
  defp final?(_entry, source_id, opts), do: not supervisor(opts).subtree_alive?(source_id)

  defp fetch(source_id, opts), do: RuntimeStatus.fetch(runtime_status(opts), source_id)

  defp supervisor(opts), do: Keyword.get(opts, :mcp_supervisor, McpSupervisor)
  defp runtime_status(opts), do: Keyword.get(opts, :runtime_status, RuntimeStatus)
  defp now_ms, do: System.monotonic_time(:millisecond)
end
