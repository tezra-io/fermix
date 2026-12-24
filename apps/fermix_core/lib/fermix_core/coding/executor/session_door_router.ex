defmodule FermixCore.Coding.Executor.SessionDoorRouter do
  @moduledoc """
  The door's one route, `POST /mcp`: the part of the Model Context Protocol a
  server of two tools needs, one JSON-RPC message a request and one JSON answer
  to it. It sends no event stream and keeps no protocol session, so a `GET` or
  a `DELETE`, by which a client asks for those, is refused as the protocol has
  it (405).

  Before the body is read the request must come from no page of a browser and be
  addressed to this listener itself (403), carry a key a session's live owner
  holds now (401), and say a length of at most 128 KB (411, 413). The key is
  taken off the request before anything else, so nothing later can show it.
  """
  @behaviour Plug

  import Plug.Conn

  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Executor.SessionDoor
  alias FermixCore.Coding.Executor.SessionTools

  @body_bytes 131_072
  # A tool's own waits, on the stores, are far shorter.
  @call_ms 60_000

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, opts) do
    Process.flag(:sensitive, true)
    presented = get_req_header(conn, "authorization")
    conn = delete_req_header(conn, "authorization")

    with :ok <- sessions(conn),
         :ok <- routed(conn),
         :ok <- addressed(conn),
         {:ok, owner} <- owner(presented, opts),
         :ok <- sized(conn),
         {:ok, message, conn} <- message(conn) do
      respond(conn, message, owner, opts)
    else
      {:refuse, 405, words} -> conn |> put_resp_header("allow", "POST") |> refuse(405, words)
      {:refuse, status, words} -> refuse(conn, status, words)
      {:invalid, conn, code, words} -> json(conn, 400, failure(nil, code, words))
    end
  end

  defp routed(%{path_info: ["mcp"], method: "POST"}), do: :ok
  defp routed(%{path_info: ["mcp"]}), do: {:refuse, 405, "Only POST is served here."}
  defp routed(_conn), do: {:refuse, 404, "Not found."}

  # A page in the person's browser can write to this very address, and its
  # browser then says which page that is. No session's client sends the header.
  defp sessions(conn) do
    if get_req_header(conn, "origin") == [],
      do: :ok,
      else: {:refuse, 403, "This server takes nothing from a browser."}
  end

  # A page whose own name was made to resolve to this computer is of the same
  # origin as what it asks for, so its browser may name none, but the name shows.
  defp addressed(conn) do
    %{port: port} = get_sock_data(conn)

    if get_req_header(conn, "host") == ["127.0.0.1:#{port}"],
      do: :ok,
      else: {:refuse, 403, "This is not the address of this server."}
  end

  defp owner([value], opts) do
    with [scheme, token] <- String.split(value, " ", parts: 2),
         "bearer" <- String.downcase(scheme),
         {:ok, owner} <- SessionDoor.owner(opts, token) do
      {:ok, owner}
    else
      _other -> unauthorized()
    end
  end

  defp owner(_none_or_many, _opts), do: unauthorized()

  defp unauthorized, do: {:refuse, 401, "No open session has this key."}

  defp sized(conn) do
    with [value] <- get_req_header(conn, "content-length"),
         {bytes, ""} when bytes >= 0 <- Integer.parse(value) do
      if bytes <= @body_bytes,
        do: :ok,
        else: {:refuse, 413, "The body is larger than 128 KB."}
    else
      _none -> {:refuse, 411, "Send the body with one Content-Length."}
    end
  end

  defp message(conn) do
    with {:ok, body, conn} <- read_body(conn, length: @body_bytes) do
      case Jason.decode(body) do
        {:ok, %{"method" => method} = message} when is_binary(method) -> {:ok, message, conn}
        {:ok, _other} -> {:invalid, conn, -32_600, "Send one JSON-RPC message."}
        {:error, _} -> {:invalid, conn, -32_700, "The body is not JSON."}
      end
    else
      _short -> {:refuse, 408, "The body did not arrive."}
    end
  end

  # A message without an ID, such as `notifications/initialized`, wants no answer.
  defp respond(conn, message, _owner, _opts) when not is_map_key(message, "id"),
    do: send_resp(conn, 202, "")

  defp respond(conn, %{"id" => id, "method" => method} = message, owner, opts) do
    case result(method, message["params"] || %{}, owner, opts) do
      {:ok, result} -> json(conn, 200, %{"jsonrpc" => "2.0", "id" => id, "result" => result})
      {:error, code, words} -> json(conn, 200, failure(id, code, words))
    end
  end

  # Whatever protocol version the client speaks, these messages are the same.
  defp result("initialize", %{"protocolVersion" => version}, _owner, _opts)
       when is_binary(version) do
    vsn = :fermix_core |> Application.spec(:vsn) |> to_string()
    info = %{"name" => SessionTools.server(), "version" => vsn}

    {:ok,
     %{"protocolVersion" => version, "capabilities" => %{"tools" => %{}}, "serverInfo" => info}}
  end

  defp result("ping", _params, _owner, _opts), do: {:ok, %{}}

  defp result("tools/list", _params, _owner, _opts) do
    tools =
      for %{name: name, description: says, input_schema: schema} <- SessionTools.specs(),
          do: %{"name" => name, "description" => says, "inputSchema" => schema}

    {:ok, %{"tools" => tools}}
  end

  defp result("tools/call", %{"name" => name} = params, owner, opts) when is_binary(name) do
    case called(owner, name, params["arguments"] || %{}, opts) do
      :unknown ->
        {:error, -32_602, "There is no such tool."}

      {text, error} ->
        {:ok, %{"content" => [%{"type" => "text", "text" => text}], "isError" => error}}
    end
  end

  defp result(method, _params, _owner, _opts) when method in ["initialize", "tools/call"],
    do: {:error, -32_602, "The parameters are not this method's."}

  defp result(_method, _params, _owner, _opts), do: {:error, -32_601, "There is no such method."}

  # In a task, as a call through Claude's driver is: one that fails is answered
  # as failed and takes nothing with it.
  defp called(owner, name, arguments, opts) do
    tasks = Keyword.get(opts, :task_supervisor, FermixCore.TaskSupervisor)

    task =
      Task.Supervisor.async_nolink(tasks, fn ->
        Process.flag(:sensitive, true)

        with {:ok, caller} <- Live.tool_turn(owner),
             do: SessionTools.call(caller, name, arguments),
             else: ({:error, reason} -> SessionTools.failed(name, reason))
      end)

    case Task.yield(task, @call_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, answer} -> answer
      _lost -> SessionTools.failed(name, :outcome_unknown)
    end
  end

  defp failure(id, code, words),
    do: %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => words}}

  defp refuse(conn, status, words), do: json(conn, status, %{"error" => words})

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
