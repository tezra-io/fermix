defmodule FermixCore.Coding.Executor.CodexRPC do
  @moduledoc """
  Non-interactive app-server RPCs on the worker. Only a fixed operation
  chosen by the engine can be sent. The caller owns the bounded exchange.
  """
  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Executor.Probe
  alias FermixCore.Coding.Executor.WorkerManager

  @client %{name: "fermix", title: "Fermix", version: "1"}
  @methods ~w(account/read account/login/start account/login/cancel thread/list thread/name/set
              thread/fork turn/start model/list config/read configRequirements/read
              account/rateLimits/read collaborationMode/list skills/list)
  # How long each reply Codex gives from this computer may take,
  # initialize's included.
  @reply_ms 10_000
  # Codex answers these from OpenAI over the network, where ten seconds and more
  # were measured for an account read, or once it read a whole thread.
  @network ~w(account/read account/rateLimits/read model/list thread/fork)
  @network_ms 30_000
  # The close: its cancel reaches the worker within WorkerManager's 5 s call bound.
  @close_ms 5_000
  @type conn :: %{
          stream: WorkerManager.stream(),
          rest: binary(),
          monitor: reference(),
          reply_ms: pos_integer(),
          network_ms: pos_integer(),
          last_words: boolean()
        }

  @doc """
  The whole-session limit of a session that makes `local` calls Codex
  answers from this computer and `network` ones it answers from OpenAI
  or from a whole thread (`@network`) after its initialize: every reply at its
  own wait, then the close. A shorter one would end the session before its
  own reply waits do.
  """
  @spec session_ms(non_neg_integer(), non_neg_integer()) :: pos_integer()
  def session_ms(local, network \\ 0)
      when is_integer(local) and local >= 0 and is_integer(network) and network >= 0 and
             local + network > 0,
      do: (local + 1) * @reply_ms + network * @network_ms + @close_ms

  @doc "How Codex's app-server is started, with no limit on how long it may run."
  @spec spec(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def spec(exe, opts) when is_binary(exe) and is_list(opts) do
    with {:ok, spec} <- Native.setup("codex", exe, ["app-server", "--listen", "stdio://"], opts),
         do:
           {:ok, spec |> Map.drop([:max_output_bytes, :timeout_ms]) |> Map.put(:mode, "account")}
  end

  @doc """
  Every opener states its session's limit as `timeout_ms` (`session_ms/2`).
  With `:last_words`, a server that ends before it answers gives what it wrote
  last beside the reason (`Probe.next/4`), for the owner to read.
  A test may shorten the wait for a reply from this computer (`:reply_ms`)
  or from the network (`:network_ms`).
  """
  @spec open(String.t(), keyword()) :: {:ok, conn()} | {:error, term()}
  def open(exe, opts) when is_binary(exe) and is_list(opts) do
    worker = Keyword.get(opts, :worker, WorkerManager)
    limit = Keyword.fetch!(opts, :timeout_ms)

    with {:ok, spec} <- spec(exe, opts),
         limits = %{max_output_bytes: 16_777_216, timeout_ms: limit},
         {:ok, stream} <- WorkerManager.start(Map.merge(spec, limits), worker) do
      init(%{
        stream: stream,
        rest: "",
        monitor: Process.monitor(stream.host),
        reply_ms: Keyword.get(opts, :reply_ms, @reply_ms),
        network_ms: Keyword.get(opts, :network_ms, @network_ms),
        last_words: Keyword.get(opts, :last_words, false)
      })
    end
  end

  # Codex lists a thread's helpers only for a client that asks for its
  # experimental API, as the worker's own turns do (`FermixCoding.Codex`).
  @spec initialize() :: map()
  def initialize do
    params = %{clientInfo: @client, capabilities: %{experimentalApi: true}}
    %{id: 1, method: "initialize", params: params}
  end

  defp init(conn) do
    with :ok <- send_line(conn, initialize()),
         {:ok, _, next} <- response(conn, 1, conn.reply_ms),
         :ok <- send_line(next, %{method: "initialized"}) do
      {:ok, next}
    else
      {:error, reason} ->
        close(conn)
        {:error, reason}
    end
  end

  @spec close(conn()) :: :ok | {:error, term()}
  def close(%{stream: stream, monitor: mon}), do: Native.close(stream, mon)

  @spec call(conn(), integer(), String.t(), map()) :: {:ok, term(), conn()} | {:error, term()}
  def call(conn, id, method, params)
      when is_integer(id) and method in @methods and is_map(params) do
    with :ok <- send_line(conn, %{method: method, id: id, params: params}),
         do: response(conn, id, reply_ms(conn, method))
  end

  @doc """
  `call/4` for a question that a Codex from before it does not know: that it says so is an
  answer, `:refused`, and the session goes on. Any other error is one.
  """
  @spec ask(conn(), integer(), String.t(), map()) ::
          {:ok, term() | :refused, conn()} | {:error, term()}
  def ask(conn, id, method, params)
      when is_integer(id) and method in @methods and is_map(params) do
    with :ok <- send_line(conn, %{method: method, id: id, params: params}),
         do: response(conn, id, reply_ms(conn, method), &unknown/1)
  end

  defp reply_ms(conn, method) when method in @network, do: conn.network_ms
  defp reply_ms(conn, _method), do: conn.reply_ms

  defp send_line(conn, msg) do
    with {:ok, line} <- Jason.encode(msg), do: Probe.write(conn, line <> "\n")
  end

  # Codex calls a method it does not know an invalid request.
  defp unknown(%{"code" => code}) when code in [-32_600, -32_601], do: {:done, :refused}
  defp unknown(error), do: rejected(error)

  defp rejected(_error), do: {:error, :rpc_rejected}

  defp response(conn, id, wait, refused \\ &rejected/1) do
    next(
      conn,
      fn
        %{"id" => ^id, "result" => result} -> {:done, result}
        %{"id" => ^id, "error" => error} -> refused.(error)
        %{"id" => _, "method" => _} -> {:error, :unexpected_request}
        _ -> :skip
      end,
      wait
    )
  end

  @spec next(conn(), (map() -> term()), pos_integer()) :: {:ok, term(), conn()} | {:error, term()}
  defdelegate next(conn, pick, timeout), to: Probe

  @spec next(conn(), (map() -> term()), pos_integer(), pos_integer()) ::
          {:ok, term(), conn()} | {:error, term()}
  defdelegate next(conn, pick, timeout, lines), to: Probe
end
