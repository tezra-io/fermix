defmodule FermixCoding.Claude.SessionTools do
  @moduledoc """
  Fermix's own tools for a Claude Code session. Claude Code takes a tool
  server from its host over the control channel it already has open, so no
  other process or port is involved: it is told the server's name as the
  session opens, sends it MCP messages as control requests, and waits for the
  answer to each. What the server is and offers is answered here. A call is
  the engine's to run, and its answer comes back by the call's reference.
  """
  alias FermixCoding.Driver

  # The calls of one turn that can wait for the engine at once.
  @open 8
  # A call's arguments as JSON, in bytes: room for the longest message one
  # session can send another, whatever its characters are escaped to.
  @arguments 131_072
  @version "1.0.0"
  @unknown_method -32_601
  @bad_params -32_602

  @typedoc """
  What the engine offers: the server's name, its tools as MCP lists them,
  each tool's name by the one Claude Code asks permission under, and whether
  the engine heard that Claude Code runs without them.
  """
  @type offer :: %{
          server: String.t(),
          tools: [map(), ...],
          gates: %{String.t() => String.t()},
          missing: boolean()
        }

  # The server's own messages, and nothing for a session offered no tools.
  defguard message?(s, server) when is_map(s.tools) and server == s.tools.server

  # A permission request for a tool Fermix offered, on Fermix's own server
  # and from its host: a server of the same name in the owner's settings is
  # another one.
  defguard offered?(s, tool, server, source)
           when message?(s, server) and source == "sdk" and is_map_key(s.tools.gates, tool)

  @doc "The tools an `open` carries, nil when it carries none."
  @spec offer(map()) :: {:ok, offer() | nil} | {:error, :invalid_control}
  def offer(%{"tools" => %{"server" => server, "tools" => [_ | _] = tools}})
      when is_binary(server) and server != "" do
    if Enum.all?(tools, &tool?/1) do
      gates = Map.new(tools, &{"mcp__#{server}__#{&1["name"]}", &1["name"]})
      {:ok, %{server: server, tools: Enum.map(tools, &listed/1), gates: gates, missing: false}}
    else
      {:error, :invalid_control}
    end
  end

  def offer(%{"tools" => _}), do: {:error, :invalid_control}
  def offer(open) when is_map(open), do: {:ok, nil}

  defp tool?(%{"name" => name, "description" => words, "input_schema" => schema}),
    do: is_binary(name) and name != "" and is_binary(words) and is_map(schema)

  defp tool?(_tool), do: false

  defp listed(tool),
    do: %{
      "name" => tool["name"],
      "description" => tool["description"],
      "inputSchema" => tool["input_schema"]
    }

  @doc "What `initialize` says of the tools."
  @spec opening(offer() | nil) :: map()
  def opening(nil), do: %{}
  def opening(%{server: server}), do: %{"sdkMcpServers" => [server]}

  @doc """
  An MCP message for Fermix's server, in any stage: Claude Code sets the
  server up before it answers `initialize`, and can ask it again at rest.
  """
  @spec receive_message(map(), String.t(), map()) :: Driver.reply()
  def receive_message(s, id, %{"method" => "tools/call"} = message) when is_binary(id),
    do: call(s, id, message)

  def receive_message(s, id, %{"method" => method} = message)
      when is_binary(id) and is_binary(method),
      do: {:ok, s, [answered(id, message, said(s.tools, method, message["params"]))]}

  def receive_message(_s, _id, _message), do: {:error, :unsupported_decision}

  # A notification waits for its request's answer all the same.
  defp said(tools, "initialize", %{"protocolVersion" => version}) when is_binary(version) do
    %{
      "result" => %{
        "protocolVersion" => version,
        "capabilities" => %{"tools" => %{}},
        "serverInfo" => %{"name" => tools.server, "version" => @version}
      }
    }
  end

  defp said(_tools, "initialize", _params), do: error(@bad_params, "No protocol version")
  defp said(_tools, "ping", _params), do: %{"result" => %{}}
  defp said(_tools, "notifications/" <> _, _params), do: %{"result" => %{}}
  defp said(tools, "tools/list", _params), do: %{"result" => %{"tools" => tools.tools}}
  defp said(_tools, _method, _params), do: error(@unknown_method, "Method not found")

  # A call belongs to the turn that made it, a turn Claude Code started of
  # its own before the owner's message included.
  defp call(s, id, %{"params" => %{"name" => name} = params} = message) do
    arguments = Map.get(params, "arguments", %{})

    cond do
      name not in Map.values(s.tools.gates) or not is_map(arguments) ->
        {:ok, s, [answered(id, message, error(@bad_params, "No such tool or arguments"))]}

      s.stopped or not turning?(s) ->
        refused(s, id, message, "No turn is running that this call could belong to.")

      map_size(s.calls) >= @open ->
        refused(s, id, message, "Only #{@open} calls can wait at once. Try again after one.")

      byte_size(Jason.encode!(arguments)) > @arguments ->
        refused(s, id, message, "The arguments are too large.")

      true ->
        asked(s, id, message, name, arguments)
    end
  end

  defp call(s, id, message),
    do: {:ok, s, [answered(id, message, error(@bad_params, "No tool named"))]}

  defp turning?(s), do: s.stage in [:running, :held] or s.own_turn == :running

  defp asked(s, id, message, name, arguments) do
    ref = Driver.token()
    step = get_in(message, ["params", "_meta", "claudecode/toolUseId"])
    open = %{id: id, message: Map.take(message, ["id"]), step: step}
    event = %{"type" => "tool_call", "ref" => ref, "name" => name, "arguments" => arguments}
    {:ok, put_in(s.calls[ref], open), [{:event, event}]}
  end

  @doc "The engine's answer to a call. One for a call or a turn that is gone is dropped."
  @spec answer(map(), map()) :: Driver.reply()
  def answer(%{stage: :done} = s, _message), do: {:ok, s, []}

  def answer(s, %{"ref" => ref, "text" => text, "error" => error?})
      when is_binary(ref) and is_binary(text) and is_boolean(error?) do
    case Map.pop(s.calls, ref) do
      {nil, _calls} ->
        {:ok, s, []}

      {open, calls} ->
        {:ok, %{s | calls: calls}, [answered(open.id, open.message, content(text, error?))]}
    end
  end

  def answer(_s, _message), do: {:error, :invalid_control}

  defp refused(s, id, message, text), do: {:ok, s, [answered(id, message, content(text, true))]}

  defp content(text, error?),
    do: %{"result" => %{"content" => [%{"type" => "text", "text" => text}], "isError" => error?}}

  defp error(code, words), do: %{"error" => %{"code" => code, "message" => words}}

  defp answered(id, message, body) do
    reply = Map.merge(%{"jsonrpc" => "2.0", "id" => message["id"] || 0}, body)
    response(id, %{"mcp_response" => reply})
  end

  defp response(id, body) do
    {:write,
     %{
       "type" => "control_response",
       "response" => %{"subtype" => "success", "request_id" => id, "response" => body}
     }}
  end

  @doc """
  Lets a tool Fermix offered run. Each call asks first, and the owner is not
  asked: the engine checks what every call may do.
  """
  @spec allow(map(), map()) :: Driver.reply()
  def allow(s, %{
        "request_id" => id,
        "request" => %{"tool_use_id" => step, "input" => input}
      })
      when is_binary(id) and is_binary(step) and is_map(input) do
    body = %{"behavior" => "allow", "updatedInput" => input, "toolUseID" => step}
    {:ok, s, [response(id, body)]}
  end

  def allow(_s, _request), do: {:error, :unsupported_decision}

  @doc "Forgets the calls that no longer wait: one withdrawn, or those whose steps have results."
  @spec forget(map(), {:id, String.t()} | {:steps, [String.t()]}) :: map()
  def forget(s, {:id, id}),
    do: %{s | calls: Map.reject(s.calls, fn {_ref, open} -> open.id == id end)}

  def forget(s, {:steps, steps}) when is_list(steps),
    do: %{s | calls: Map.reject(s.calls, fn {_ref, open} -> open.step in steps end)}

  @doc """
  A session whose CLI lists no server of Fermix's as its turn begins, or one
  that failed, works without the tools. The engine hears of it once.
  """
  @spec listed(map(), map()) :: {map(), [Driver.action()]}
  def listed(%{tools: %{missing: false, server: name}} = s, %{"mcp_servers" => servers})
      when is_list(servers) do
    case Enum.find(servers, &match?(%{"name" => ^name}, &1)) do
      %{"status" => status} when status in ["connected", "pending"] -> {s, []}
      nil -> missing(s, "Claude Code does not list Fermix's tools.")
      _other -> missing(s, "Claude Code could not connect to Fermix's tools.")
    end
  end

  def listed(s, _init), do: {s, []}

  defp missing(s, reason),
    do:
      {put_in(s.tools.missing, true),
       [{:event, %{"type" => "tools_unavailable", "reason" => reason}}]}
end
