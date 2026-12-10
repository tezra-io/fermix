defmodule FermixTestSupport.FileServerCalls do
  @moduledoc """
  The requests a piece of test code sends the VM's one file server
  (`:file_server_2`), which runs every `File` call in the VM one at a time to
  its end. A helper nearly every test runs must not put its file work there:
  every other test's file calls queue behind it, and on a slow runner that
  queue reached a minute and timed out tests that had nothing to do with it.
  Such a helper works in its own process (`File` with its `[:raw]` option,
  `:file` with `:raw`, `:prim_file` where neither has a raw form; the
  `raw: true` keyword is not the option and still asks the server), and this
  is how a test holds it to that.

  While `fun` runs, a `:sys` debug function on the server keeps each request
  from the calling process or one started under it through `Task`, `GenServer`
  or a supervisor, which record it in `$callers` or `$ancestors`; a bare
  `spawn` records neither and is not counted. The requests are kept in the
  server and read back from its status, so nothing `fun` does to its mailbox
  loses one. The function changes that VM-wide server while `fun` runs, so a
  test using it runs `async: false`, and it removes itself at the next request
  once the caller is gone, should the caller die before removing it.
  """

  @typedoc "A request's name, and the path it names where it names one."
  @type request :: {atom(), String.t() | nil}

  # The server answers a system message in its queue's order, behind every
  # file call already waiting, and on a loaded runner that queue reached a
  # minute.
  @server_wait 60_000

  @doc "Runs `fun`, and returns its result with the requests it sent, in order."
  @spec requests((-> result)) :: {result, [request()]} when result: term()
  def requests(fun) when is_function(fun, 0) do
    server = Process.whereis(:file_server_2)
    id = make_ref()
    :ok = :sys.install(server, {id, record(self()), []}, @server_wait)

    try do
      result = fun.()
      {result, recorded!(server, id)}
    after
      :ok = :sys.remove(server, id, @server_wait)
    end
  end

  # Runs inside the file server, so it calls nothing that asks it. A debug
  # function that raises is dropped without a word, which recorded!/2 catches.
  defp record(owner) do
    fn
      requests, {:in, {:"$gen_call", {pid, _tag}, request}}, _server ->
        cond do
          not Process.alive?(owner) -> :done
          ours?(pid, owner) -> [describe(request) | requests]
          true -> requests
        end

      requests, _event, _server ->
        requests
    end
  end

  defp recorded!(server, id) do
    {:status, _pid, _module, [_dictionary, _sys_state, _parent, debug | _misc]} =
      :sys.get_status(server, @server_wait)

    case List.keyfind(debug, id, 0) do
      {^id, {_fun, requests}} -> Enum.reverse(requests)
      nil -> raise "the file-server probe was dropped while it ran, so its count is not a count"
    end
  end

  defp ours?(owner, owner), do: true

  defp ours?(pid, owner) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} ->
        owner in Keyword.get(dictionary, :"$callers", []) or
          owner in Keyword.get(dictionary, :"$ancestors", [])

      nil ->
        false
    end
  end

  defp describe(request) when is_tuple(request),
    do: {elem(request, 0), path(request)}

  defp describe(request) when is_atom(request), do: {request, nil}

  defp path(request) when tuple_size(request) > 1 do
    case elem(request, 1) do
      path when is_binary(path) -> path
      path when is_list(path) -> List.to_string(path)
      _other -> nil
    end
  end

  defp path(_request), do: nil
end
