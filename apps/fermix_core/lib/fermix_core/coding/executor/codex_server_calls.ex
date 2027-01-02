defmodule FermixCore.Coding.Executor.CodexServerCalls do
  @moduledoc """
  What `CodexServerState` and its parts have in common: what they want done, which
  `CodexServer` does in the order it was asked for, and the calls to Codex's server that
  wait for a reply. Each reply has a limit, and a server that misses it is let go of.
  """

  @reply_ms 10_000
  # Codex has far fewer kinds of request than this. What is past it is a server gone wrong.
  @logged 32

  @typedoc """
  What the process is to do: write to the server, ask whose a session is, hold a card, tell
  the holder something of one, send a message back after a while, count a request
  (`FermixCore.Coding.Telemetry.terminal_request/1`), log, or let go of the server. `:ready`
  says that the server took the connection.
  """
  @type action ::
          {:send, map()}
          | {:session, String.t()}
          | {:hold, term(), map()}
          | {:closing, String.t()}
          | {:unconfirmed, String.t()}
          | {:ended, String.t(), map()}
          | {:timer, term(), pos_integer()}
          | {:point, map()}
          | {:log, term()}
          | {:drop, atom()}
          | :ready

  @spec emit(map(), action()) :: map()
  def emit(state, action), do: %{state | out: [action | state.out]}

  @doc "Calls `method`. Its reply comes back as `what` (`replied/2`)."
  @spec call(map(), term(), String.t(), map()) :: map()
  def call(state, what, method, params) when is_binary(method) and is_map(params) do
    id = state.next

    %{state | next: id + 1, calls: Map.put(state.calls, id, what)}
    |> emit({:send, %{"id" => id, "method" => method, "params" => params}})
    |> emit({:timer, {:reply, id}, @reply_ms})
  end

  @doc "What a reply is to, nil for one that nothing waits for."
  @spec replied(map(), term()) :: {term() | nil, map()}
  def replied(state, id) do
    {what, calls} = Map.pop(state.calls, id)
    {what, %{state | calls: calls}}
  end

  @doc "Logs `what` the first time, whatever connection it was on."
  @spec log_once(map(), term()) :: map()
  def log_once(state, what) do
    if MapSet.member?(state.logged, what) or MapSet.size(state.logged) >= @logged,
      do: state,
      else: emit(%{state | logged: MapSet.put(state.logged, what)}, {:log, what})
  end
end
