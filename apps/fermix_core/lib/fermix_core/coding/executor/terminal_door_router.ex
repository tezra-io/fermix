defmodule FermixCore.Coding.Executor.TerminalDoorRouter do
  @moduledoc """
  The terminal door's one route, `POST /permission-request`: what a CLI in a
  terminal asks approval for, as the CLI words it, and what that CLI is told.

  A request says a length of at most 4 MiB (411, 413) and is one JSON object
  (400). What it asks, and in whose words the answer is, is known to the `source` the
  door was opened with, a module of this behaviour and its options. It is asked in the
  connection's own process, which may wait there for hours: that process serves one
  request and takes no call. `{}` decides nothing. A 503 is no answer at all. Either
  way the question stays with the terminal.

  The log never says what a request holds: a command, a path and a session are the
  owner's.
  """
  @behaviour Plug

  import Plug.Conn

  @segment "permission-request"
  # A request to write a file carries the whole file.
  @body_bytes 4_194_304

  @doc """
  What the CLI is told, and what is left to do then, or `:drop` where Fermix can say
  nothing. `then_do` is given `:sent`, which says no more than that the answer left
  here, or `:unsent` when the one who asked was gone.
  """
  @callback ask(request :: map(), opts :: keyword()) ::
              {:reply, body :: map(), then_do :: (:sent | :unsent -> :ok)} | :drop

  @doc "One came that is no request, and is refused for `reason`."
  @callback refused(reason :: atom(), opts :: keyword()) :: :ok

  @doc "The route, for the address a script is given."
  @spec path() :: String.t()
  def path, do: "/" <> @segment

  @impl true
  def init(opts) do
    {source, known} = Keyword.fetch!(opts, :source)
    true = is_atom(source) and is_list(known)
    {source, known}
  end

  @impl true
  def call(conn, {source, opts}) do
    Process.flag(:sensitive, true)

    with :ok <- routed(conn),
         :ok <- sized(conn),
         {:ok, body, conn} <- received(conn),
         {:ok, request} <- object(body) do
      answer(conn, source.ask(request, opts))
    else
      {:refuse, 405, words} ->
        conn |> put_resp_header("allow", "POST") |> refuse(405, words)

      {:refuse, status, words} ->
        refuse(conn, status, words)

      {:refuse, status, words, reason} ->
        :ok = source.refused(reason, opts)
        refuse(conn, status, words)
    end
  end

  # The server raises where nobody is at the other end, and takes that for the end of
  # the connection, with no word in the log.
  defp answer(conn, {:reply, body, then_do}) do
    conn = json(conn, 200, body)
    :ok = then_do.(:sent)
    conn
  rescue
    gone in Bandit.TransportError ->
      :ok = then_do.(:unsent)
      reraise gone, __STACKTRACE__
  end

  defp answer(conn, :drop), do: refuse(conn, 503, "Fermix has no answer.")

  defp routed(%{path_info: [@segment], method: "POST"}), do: :ok
  defp routed(%{path_info: [@segment]}), do: {:refuse, 405, "Only POST is served here."}
  defp routed(_conn), do: {:refuse, 404, "Not found."}

  defp sized(conn) do
    with [value] <- get_req_header(conn, "content-length"),
         {bytes, ""} when bytes >= 0 <- Integer.parse(value) do
      if bytes <= @body_bytes,
        do: :ok,
        else: {:refuse, 413, "The body is larger than 4 MiB.", :too_large}
    else
      _none -> {:refuse, 411, "Send the body with one Content-Length.", :no_length}
    end
  end

  defp received(conn) do
    case read_body(conn, length: @body_bytes) do
      {:ok, body, conn} -> {:ok, body, conn}
      _short -> {:refuse, 408, "The body did not arrive.", :cut_short}
    end
  end

  defp object(body) do
    case Jason.decode(body) do
      {:ok, %{} = request} -> {:ok, request}
      _other -> {:refuse, 400, "Send one JSON object.", :malformed}
    end
  end

  defp refuse(conn, status, words), do: json(conn, status, %{"error" => words})

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
