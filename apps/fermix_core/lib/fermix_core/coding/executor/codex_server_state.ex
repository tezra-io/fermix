defmodule FermixCore.Coding.Executor.CodexServerState do
  @moduledoc """
  What Codex's shared server says and what follows from it, without doing any of it: each
  function takes the state and what came, and gives the new state and what `CodexServer` is
  to do, in order (`t:FermixCore.Coding.Executor.CodexServerCalls.action/0`).

  A message only changes what is known: of the threads (`CodexServerThreads`) and of what
  they ask (`CodexServerAsks`). Then one pass does whatever is missing in what is known now,
  so nothing depends on the order the server says things in. It says some of them before
  the reply that asked for them, and some after.

  The state is that of one connection, but for two things: the questions answered from here,
  which a later connection does not ask again, and what was logged.
  """
  alias FermixCore.Coding.Executor.CodexServerAsks
  alias FermixCore.Coding.Executor.CodexServerCalls
  alias FermixCore.Coding.Executor.CodexServerThreads

  @client %{"name" => "fermix", "title" => "Fermix", "version" => "1"}
  # What comes most often, or can be longest, and is not read here: the text as it is
  # written, and the whole change, plan and count of a turn each time they grow.
  @unread ~w(item/agentMessage/delta item/commandExecution/outputDelta
             item/fileChange/outputDelta item/reasoning/summaryTextDelta
             item/reasoning/textDelta item/plan/delta item/mcpToolCall/progress
             turn/diff/updated turn/plan/updated thread/tokenUsage/updated)
  # Far more threads than a computer has terminals. What is past them is learned of once
  # its status changes.
  @list_pages 20

  @type t :: map()
  @type next :: {t(), [CodexServerCalls.action()]}

  @doc "`home` is the owner's home folder, in whose terms a card names a path."
  @spec new(String.t() | nil) :: t()
  def new(home) when is_binary(home) or is_nil(home), do: fresh(home, [], MapSet.new())

  defp fresh(home, given, logged) do
    %{
      home: home,
      now: 0,
      out: [],
      ready: false,
      next: 1,
      calls: %{},
      threads: %{},
      asks: %{},
      nth: 1,
      given: given,
      logged: logged
    }
  end

  @doc "The connection stands."
  @spec opened(t()) :: next()
  def opened(state) do
    offered = %{"experimentalApi" => true, "optOutNotificationMethods" => @unread}
    params = %{"clientInfo" => @client, "capabilities" => offered}
    state |> CodexServerCalls.call(:initialize, "initialize", params) |> given()
  end

  @doc "A message of the server's, `now` in monotonic ms."
  @spec heard(t(), map(), integer()) :: next()
  def heard(state, message, now) when is_map(message) and is_integer(now),
    do: %{state | now: now} |> hear(message) |> settled()

  @doc "A look, every few seconds while the connection stands."
  @spec look(t(), integer()) :: next()
  def look(state, now) when is_integer(now) do
    %{state | now: now} |> CodexServerThreads.look() |> CodexServerAsks.look() |> settled()
  end

  @doc "What the store said of the session `id`."
  @spec session(t(), String.t(), {:ok, map()} | {:error, term()}) :: next()
  def session(state, id, said), do: state |> CodexServerThreads.session(id, said) |> settled()

  @doc "What the holder said of a card it was handed."
  @spec held(t(), term(), {:ok, String.t()} | {:error, term()}) :: next()
  def held(state, key, said), do: state |> CodexServerAsks.held(key, said) |> settled()

  @doc "An app's answer to `card`."
  @spec answered(t(), String.t(), map(), integer()) :: next()
  def answered(state, card, answer, now) when is_binary(card) and is_integer(now),
    do: %{state | now: now} |> CodexServerAsks.answered(card, answer) |> settled()

  @doc "A time that was asked for is up."
  @spec timer(t(), term(), integer()) :: next()
  def timer(state, {:reply, id}, now) when is_integer(now) do
    if is_map_key(state.calls, id),
      do: state |> CodexServerCalls.emit({:drop, :no_reply}) |> given(),
      else: {state, []}
  end

  def timer(state, name, now) when is_integer(now),
    do: %{state | now: now} |> CodexServerAsks.timer(name) |> settled()

  @doc "The holder of the cards is gone."
  @spec holder_gone(t()) :: next()
  def holder_gone(state), do: state |> CodexServerAsks.holder_gone() |> settled()

  @doc "The connection is gone. What is left is for the next one."
  @spec closed(t(), atom(), integer()) :: next()
  def closed(state, reason, now) when is_atom(reason) and is_integer(now) do
    {state, actions} = %{state | now: now} |> CodexServerAsks.closed(reason) |> given()
    {fresh(state.home, state.given, state.logged), actions}
  end

  @doc "What of it may be shown: how much there is, never what or whose."
  @spec printable(t()) :: map()
  def printable(state) do
    counted = Map.new([:calls, :threads, :asks], &{&1, map_size(state[&1])})
    Map.merge(%{ready: state.ready, given: length(state.given)}, counted)
  end

  # Nothing is asked of a server that has not taken the connection yet.
  defp settled(%{ready: false} = state), do: given(state)

  defp settled(state) do
    state
    |> CodexServerThreads.learn()
    |> CodexServerAsks.settle()
    |> CodexServerThreads.follow()
    |> given()
  end

  defp given(state), do: {%{state | out: []}, Enum.reverse(state.out)}

  # --- a message --------------------------------------------------------------------

  defp hear(state, %{"id" => _, "method" => method} = request) when is_binary(method) do
    state |> followed(request["params"]) |> CodexServerAsks.request(request)
  end

  defp hear(state, %{"method" => method, "params" => params})
       when is_binary(method) and is_map(params),
       do: told(state, method, params)

  defp hear(state, %{"id" => id} = reply) do
    case CodexServerCalls.replied(state, id) do
      {nil, state} -> state
      {what, state} -> replied(state, what, result(reply))
    end
  end

  defp hear(state, _nothing_known), do: state

  defp followed(state, %{"threadId" => id} = params) when is_binary(id),
    do: CodexServerThreads.heard(state, id, params["turnId"])

  defp followed(state, _params), do: state

  defp told(state, "thread/started", %{"thread" => thread}) when is_map(thread),
    do: CodexServerThreads.described(state, thread)

  defp told(state, "thread/status/changed", %{"threadId" => id, "status" => %{} = status})
       when is_binary(id),
       do: CodexServerThreads.status(state, id, status)

  defp told(state, "thread/closed", %{"threadId" => id}) when is_binary(id),
    do: CodexServerThreads.status(state, id, %{"type" => "notLoaded"})

  defp told(state, "serverRequest/resolved", %{"threadId" => id, "requestId" => request}),
    do: CodexServerAsks.resolved(state, id, request)

  defp told(state, "turn/started", %{"threadId" => id, "turn" => %{"id" => turn}})
       when is_binary(id),
       do: CodexServerThreads.heard(state, id, turn)

  defp told(state, "turn/completed", %{"threadId" => id, "turn" => %{"id" => turn} = over})
       when is_binary(id),
       do: state |> CodexServerThreads.heard(id, turn) |> CodexServerAsks.turn_over(id, over)

  defp told(state, "item/started", %{"threadId" => id, "item" => %{} = item} = params)
       when is_binary(id) do
    state
    |> followed(params)
    |> CodexServerThreads.changes(id, item["id"], item["changes"])
  end

  defp told(state, "item/fileChange/patchUpdated", %{"threadId" => id} = params)
       when is_binary(id) do
    state
    |> followed(params)
    |> CodexServerThreads.changes(id, params["itemId"], params["changes"])
  end

  defp told(state, "item/completed", %{"threadId" => id, "item" => %{} = item} = params)
       when is_binary(id) do
    state
    |> followed(params)
    |> CodexServerThreads.done(id, item["id"])
    |> CodexServerAsks.completed(id, params["turnId"], item)
  end

  defp told(state, _method, _params), do: state

  # --- a reply ----------------------------------------------------------------------

  defp result(%{"result" => %{} = result}), do: {:ok, result}
  defp result(%{"error" => %{} = error}), do: {:error, error}
  defp result(_neither), do: {:error, %{}}

  defp replied(state, :initialize, {:ok, _server}) do
    %{state | ready: true}
    |> CodexServerCalls.emit({:send, %{"method" => "initialized"}})
    |> CodexServerCalls.emit(:ready)
    |> listed(nil, @list_pages)
  end

  defp replied(state, :initialize, {:error, _why}),
    do: CodexServerCalls.emit(state, {:drop, :refused})

  defp replied(state, {:loaded, left}, {:ok, %{"data" => ids} = page}) when is_list(ids) do
    state = ids |> Enum.filter(&is_binary/1) |> Enum.reduce(state, &loaded/2)

    case page["nextCursor"] do
      cursor when is_binary(cursor) and left > 0 -> listed(state, cursor, left)
      _last -> state
    end
  end

  # Without the list only what changes from now on is known of.
  defp replied(state, {:loaded, _left}, _unknown),
    do: CodexServerCalls.emit(state, {:drop, :refused})

  defp replied(state, {:message, key}, reply), do: CodexServerAsks.replied(state, key, reply)
  defp replied(state, call, reply), do: CodexServerThreads.replied(state, call, reply)

  defp loaded(id, state), do: CodexServerThreads.loaded(state, id)

  defp listed(state, cursor, left) do
    params = if cursor, do: %{"cursor" => cursor}, else: %{}
    CodexServerCalls.call(state, {:loaded, left - 1}, "thread/loaded/list", params)
  end
end
