defmodule FermixCore.Coding.Executor.TerminalDoorRouter do
  @moduledoc """
  The terminal door's one route, `POST /permission-request`: what a CLI in a
  terminal asks approval for, as the CLI words it, and `{}` for an answer, which
  decides nothing and leaves the question to the terminal.

  A request says a length of at most 4 MiB (411, 413) and is one JSON object
  (400). The log never says what one holds: a command, a path and a session are
  the owner's.
  """
  @behaviour Plug

  import Plug.Conn
  require Logger

  @segment "permission-request"
  # A request to write a file carries the whole file.
  @body_bytes 4_194_304

  @doc "The route, for the address a script is given."
  @spec path() :: String.t()
  def path, do: "/" <> @segment

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    Process.flag(:sensitive, true)

    with :ok <- routed(conn),
         :ok <- sized(conn),
         {:ok, body, conn} <- received(conn),
         {:ok, _request} <- object(body) do
      Logger.info("A terminal asked for an approval, and the terminal decides it")
      json(conn, 200, %{})
    else
      {:refuse, 405, words} -> conn |> put_resp_header("allow", "POST") |> refuse(405, words)
      {:refuse, status, words} -> refuse(conn, status, words)
    end
  end

  defp routed(%{path_info: [@segment], method: "POST"}), do: :ok
  defp routed(%{path_info: [@segment]}), do: {:refuse, 405, "Only POST is served here."}
  defp routed(_conn), do: {:refuse, 404, "Not found."}

  defp sized(conn) do
    with [value] <- get_req_header(conn, "content-length"),
         {bytes, ""} when bytes >= 0 <- Integer.parse(value) do
      if bytes <= @body_bytes,
        do: :ok,
        else: {:refuse, 413, "The body is larger than 4 MiB."}
    else
      _none -> {:refuse, 411, "Send the body with one Content-Length."}
    end
  end

  defp received(conn) do
    case read_body(conn, length: @body_bytes) do
      {:ok, body, conn} -> {:ok, body, conn}
      _short -> {:refuse, 408, "The body did not arrive."}
    end
  end

  defp object(body) do
    case Jason.decode(body) do
      {:ok, %{} = request} -> {:ok, request}
      _other -> {:refuse, 400, "Send one JSON object."}
    end
  end

  defp refuse(conn, status, words), do: json(conn, status, %{"error" => words})

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
