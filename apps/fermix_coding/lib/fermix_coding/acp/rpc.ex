defmodule FermixCoding.Acp.Rpc do
  @moduledoc """
  The JSON-RPC of an ACP connection: what Fermix asks, each under a number of its own, what
  it answers, and how the turn or the read ends where the program says no, or says what
  cannot be read. Such an end is the connection's: nothing is asked or read after it, and a
  turn shows what it had open as it stands.
  """
  alias FermixCoding.Acp.Shown
  alias FermixCoding.Driver
  alias FermixCoding.Wire

  # Codes of JSON-RPC, and of the protocol's own.
  @codes %{method_not_found: -32_601, invalid_params: -32_602, request_cancelled: -32_800}
  @authentication_required -32_000
  # The engine takes a session's ID of as many bytes.
  @id_bytes 256

  @typedoc "Why Fermix does not do what the program asked."
  @type refusal :: :method_not_found | :invalid_params | :request_cancelled

  @doc """
  Asks for `method`, whose answer comes for `what` (`answered/2`). `ability` is the one the
  program has to report for it, nil where the protocol asks it of every program. What it
  did not report is not asked: the turn or the read ends.
  """
  @spec ask(map(), term(), String.t(), map(), String.t() | nil) :: Driver.reply()
  def ask(%{next: id, asked: asked, can: can} = s, what, method, params, ability \\ nil)
      when is_binary(method) and is_map(params) do
    if is_nil(ability) or ability in can do
      request = %{"id" => id, "method" => method, "params" => params}
      {:ok, %{s | next: id + 1, asked: Map.put(asked, id, what)}, [written(request)]}
    else
      ended(s, :incompatible, "the program does not report #{method}")
    end
  end

  @doc "What was asked under this ID, nil where nothing was."
  @spec answered(map(), term()) :: {term() | nil, map()}
  def answered(%{asked: asked} = s, id) do
    {what, left} = Map.pop(asked, id)
    {what, %{s | asked: left}}
  end

  @doc """
  Which session an answer opened. One that was asked for by its ID may go unnamed in the
  answer, as the protocol has it.
  """
  @spec session(map(), String.t() | nil) :: {:ok, String.t()} | {:other, String.t()} | :error
  def session(%{"sessionId" => id}, wanted) when is_binary(id) and byte_size(id) in 1..@id_bytes,
    do: if(wanted in [nil, id], do: {:ok, id}, else: {:other, id})

  def session(result, wanted) when is_binary(wanted) and not is_map_key(result, "sessionId"),
    do: {:ok, wanted}

  def session(_result, _wanted), do: :error

  @spec notify(String.t(), map()) :: Driver.action()
  def notify(method, params) when is_binary(method) and is_map(params),
    do: written(%{"method" => method, "params" => params})

  @doc "The answer to the request the program made under `id`."
  @spec result(term(), map()) :: Driver.action()
  def result(id, result) when is_map(result), do: written(%{"id" => id, "result" => result})

  @doc "The answer to a request of the program that Fermix does not do."
  @spec refusal(term(), refusal(), String.t()) :: Driver.action()
  def refusal(id, why, words) when is_map_key(@codes, why) and is_binary(words) do
    error = %{"code" => Map.fetch!(@codes, why), "message" => words}
    written(%{"id" => id, "error" => error})
  end

  defp written(message), do: {:write, Map.put(message, "jsonrpc", "2.0")}

  @doc """
  The end of the turn or the read on Fermix's word, with which check failed, for the
  engine's log alone (`FermixCoding.Wire.failure/3`).
  """
  @spec ended(map(), atom(), String.t()) :: Driver.reply()
  def ended(s, code, detail) when is_map(s) and is_atom(code) and is_binary(detail),
    do: closed(s, Wire.failure(code, nil, detail))

  @doc """
  The end of the connection, with the event that says how it ended. What it still asked
  the owner takes no answer.
  """
  @spec closed(map(), map()) :: Driver.reply()
  def closed(s, event) when is_map(event) do
    {s, last} = Shown.settled(s)
    {:ok, %{s | stage: :done, pending: %{}}, last ++ [{:event, event}]}
  end

  @doc "The end of the turn or the read on an error the program answered, in its own words."
  @spec failed(map(), term()) :: Driver.reply()
  def failed(s, %{"code" => @authentication_required} = error),
    do: closed(s, Wire.failure(:signed_out, error["message"]))

  def failed(s, %{"code" => code} = error) when is_integer(code),
    do: closed(s, Wire.failure(:native_error, error["message"]))

  def failed(s, _error), do: ended(s, :invalid_event, "an error in no form of the protocol")

  @doc """
  The end of the turn on a choice the program does not take, in its own words: what was chosen
  is no longer there, which is the failure `why`. One it does not take for want of a sign-in is
  not that.
  """
  @spec refused(map(), atom(), term()) :: Driver.reply()
  def refused(s, why, %{"code" => code} = error)
      when is_atom(why) and is_integer(code) and code != @authentication_required,
      do: closed(s, Wire.failure(why, error["message"]))

  def refused(s, why, error) when is_atom(why), do: failed(s, error)

  @doc "An event with what there is to say under `key`, and as it is where there is nothing."
  @spec put_any(map(), String.t(), term()) :: map()
  def put_any(event, _key, nothing) when nothing in [nil, [], 0], do: event
  def put_any(event, key, value), do: Map.put(event, key, value)
end
