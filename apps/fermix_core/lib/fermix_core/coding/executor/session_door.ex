defmodule FermixCore.Coding.Executor.SessionDoor do
  @moduledoc """
  Where a harness calls the tools Fermix gives a session (`SessionTools`) when it
  takes a tool server only as an address it calls itself, as Codex does
  (`c:FermixCore.Coding.Harness.tools/0`). This listens on `127.0.0.1` alone, at
  whatever port is free, and serves `SessionDoorRouter` and nothing else. It listens
  from the first such session on (`open/1`), so a computer that runs none has
  nothing listening for it.

  A session's live owner takes a key of its own as its CLI starts (`admit/1`)
  and passes it to the CLI over its private pipe. Only the key's digest stays
  here, registered to that owner: a key opens its one session, and none once
  the owner is gone.

  Such a harness keeps the address a session was opened with, so the port is
  kept beside the sessions (`Coding.Registry`): a listener that dies, and this
  process itself, start again on the same one. A port it cannot listen on
  leaves those sessions without the tools and never stops the engine: it is
  tried again from one second doubling to a minute, for a day.
  """
  use GenServer
  require Logger

  alias FermixCore.Coding.Executor.SessionDoorRouter
  alias FermixCore.Coding.Executor.SessionTools

  @bind {127, 0, 0, 1}
  @key_bytes 32
  @num_acceptors 2
  @num_connections 64
  # Longer than an HTTP client commonly keeps an unused connection (90 s), so
  # that no call goes out on one that closes under it.
  @read_timeout_ms 120_000
  @http_1_options [
    max_request_line_length: 2_048,
    max_header_length: 8_192,
    max_header_count: 64
  ]
  @first_retry_ms 1_000
  @most_retry_ms 60_000
  # A day of tries at one a minute.
  @tries 1_440

  @typedoc "What a session is opened with to reach the tools."
  @type door :: %{server: String.t(), url: String.t(), token: String.t()}

  @doc """
  Options: `:registry` (the sessions' own), `:schedule` (`(message, ms) ->
  term`), `:task_supervisor` (what a call's work runs under) and `:name`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc """
  Whether a session opened now reaches the tools at this address. The first to ask
  has the listener started.
  """
  @spec open(keyword()) :: boolean()
  def open(opts) when is_list(opts) do
    registry = registry(opts)

    case published(registry) do
      %{open: open} -> open
      nil -> first(door(registry))
    end
  end

  defp first(nil), do: false

  defp first(door) do
    GenServer.call(door, :open)
  catch
    :exit, reason ->
      Logger.error("A coding session starts without Fermix's tools: #{inspect(reason)}")
      false
  end

  # This process, by the registry of the sessions it serves.
  defp door(registry) do
    with true <- there?(registry),
         [{door, nil}] <- Registry.lookup(registry, :session_door) do
      door
    else
      _none -> nil
    end
  end

  @doc """
  The door for the session the calling process owns, with a key that opens it
  for as long as that process lives. The key is in the answer and nowhere else.
  """
  @spec admit(keyword()) :: {:ok, door()} | :error
  def admit(opts) when is_list(opts) do
    registry = registry(opts)

    case published(registry) do
      %{open: true, port: port} ->
        token = Base.url_encode64(:crypto.strong_rand_bytes(@key_bytes), padding: false)
        {:ok, _} = Registry.register(registry, key(token), nil)
        {:ok, %{server: SessionTools.server(), url: "http://127.0.0.1:#{port}/mcp", token: token}}

      _closed ->
        :error
    end
  end

  @doc "The live owner whose key this is."
  @spec owner(keyword(), String.t()) :: {:ok, pid()} | :error
  def owner(opts, token) when is_list(opts) and is_binary(token) do
    with [{pid, nil}] <- Registry.lookup(registry(opts), key(token)),
         true <- Process.alive?(pid) do
      {:ok, pid}
    else
      _none -> :error
    end
  end

  defp key(token), do: {:session_key, :crypto.hash(:sha256, token)}

  defp registry(opts), do: Keyword.get(opts, :registry, FermixCore.Coding.Registry)

  defp published(registry) do
    with true <- there?(registry),
         {:ok, door} <- Registry.meta(registry, :session_door) do
      door
    else
      _none -> nil
    end
  end

  defp there?(registry), do: not is_nil(registry) and is_pid(Process.whereis(registry))

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    {:ok, _} = Registry.register(registry(opts), :session_door, nil)
    kept = published(registry(opts))

    state = %{
      opts: Keyword.take(opts, [:registry, :task_supervisor]),
      schedule: Keyword.get(opts, :schedule, &Process.send_after(self(), &1, &2)),
      port: if(kept, do: kept.port, else: 0),
      listener: nil,
      retry: nil,
      delay_ms: @first_retry_ms,
      left: @tries
    }

    {:ok, if(kept, do: listen(state), else: state)}
  end

  @impl true
  def handle_call(:open, _from, %{listener: nil, left: @tries} = state) do
    state = listen(state)
    {:reply, is_pid(state.listener), state}
  end

  def handle_call(:open, _from, state), do: {:reply, is_pid(state.listener), state}

  @impl true
  def handle_info({:EXIT, listener, reason}, %{listener: listener} = state) do
    :ok = publish(state, false)
    {:noreply, retry(%{state | listener: nil}, reason)}
  end

  def handle_info({:listen, token}, %{retry: token} = state),
    do: {:noreply, listen(%{state | retry: nil})}

  # A listener that failed to start also sends its exit.
  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{listener: listener} = state) do
    :ok = publish(state, false)
    if is_pid(listener) and Process.alive?(listener), do: Supervisor.stop(listener, :shutdown)
    :ok
  end

  defp listen(state) do
    with {:ok, listener} <- start_listener(state),
         {:ok, {_address, port}} <- ThousandIsland.listener_info(listener) do
      if state.left < @tries, do: Logger.info("Code's session tools are served again")
      state = %{state | listener: listener, port: port, delay_ms: @first_retry_ms, left: @tries}
      :ok = publish(state, true)
      state
    else
      {:error, reason} -> retry(state, reason)
      :error -> retry(state, :no_listener)
    end
  end

  defp start_listener(state) do
    Bandit.start_link(
      scheme: :http,
      ip: @bind,
      port: state.port,
      plug: {SessionDoorRouter, state.opts},
      startup_log: false,
      thousand_island_options: [
        num_acceptors: @num_acceptors,
        num_connections: @num_connections,
        read_timeout: @read_timeout_ms
      ],
      http_1_options: @http_1_options,
      http_2_options: [enabled: false],
      websocket_options: [enabled: false]
    )
  end

  # Logged as it starts and as it is given up, not at each try between.
  defp retry(%{left: 0} = state, _reason) do
    Logger.error("Code's session tools stay off until Fermix restarts: #{address(state)}")
    state
  end

  defp retry(state, reason) do
    if state.left == @tries do
      Logger.error(
        "Coding sessions are without Fermix's tools: nothing listens on #{address(state)} " <>
          "(#{inspect(reason)}); trying again"
      )
    end

    token = make_ref()
    _timer = state.schedule.({:listen, token}, state.delay_ms)
    delay = min(state.delay_ms * 2, @most_retry_ms)
    %{state | retry: token, delay_ms: delay, left: state.left - 1}
  end

  defp address(%{port: 0}), do: "127.0.0.1"
  defp address(%{port: port}), do: "127.0.0.1:#{port}"

  # A port never listened on is no address to keep.
  defp publish(%{port: 0}, false), do: :ok

  defp publish(%{opts: opts, port: port}, open?),
    do: Registry.put_meta(registry(opts), :session_door, %{port: port, open: open?})
end
