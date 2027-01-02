defmodule FermixCore.Coding.Executor.ProgramSessions do
  @moduledoc """
  What a harness's own program says of its sessions: which there are, or all of one from its
  start. It is for a harness that keeps its sessions in no file Fermix reads.

  Each answer is one start of the program through its driver, with no turn behind it
  (`c:FermixCoding.Driver.reads?/0`), and the program is gone before the answer is given.
  Whoever asks waits for it, so no process that others wait for asks.
  """
  require Logger

  alias FermixCoding.Wire
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Executor.Probe
  alias FermixCore.Coding.Executor.Sources
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harness
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.Vendors

  # What a session said again may take, as its driver writes it. A list may take the same.
  @most_bytes 16_777_216
  # The driver ends a read that takes too long. This is for a driver that says nothing.
  @read_ms 75_000
  # How many parts of its list a program is asked for in one start.
  @parts 100
  # What a page of a look holds.
  @page 50

  @doc """
  A look at all the sessions the program lists (`c:FermixCore.Coding.Harness.scan/3`), from
  one start of it with `args`. What the program reports it can do is kept before the first
  row is. A look that ends with sessions left goes on from the last one kept, by its ID, with
  another start. The one that ends with none left says which there are, so that those the
  program has no more leave the list, unless it named one that could not be read.
  """
  @spec scan(map(), Harness.keep(), [String.t()], keyword()) :: {:ok, map()} | {:error, term()}
  def scan(%{vendor: agent} = source, keep, args, opts)
      when is_map(keep) and is_list(args) and is_list(opts) do
    with {:ok, program} <- Sources.program(agent, opts),
         {:ok, said} <- run(launch(agent, program, args, nil, opts), opts, &list/1),
         {:ok, moved} <- keep.abilities.(Harnesses.reported(said.can)),
         rows = Enum.sort_by(said.rows, & &1["id"]),
         {:ok, seen} <-
           keep.pages.(&{:ok, page(rows, &1, source, opts), next(rows, &1)}, nil),
         {:ok, gone} <- all(seen, said, keep) do
      {:ok, Map.update!(seen, :changed, &(&1 + moved + gone))}
    end
  end

  defp all(%{coverage: :complete}, %{unread: 0, rows: rows}, keep),
    do: keep.listed.(Enum.map(rows, & &1["id"]))

  defp all(_seen, _said, _keep), do: {:ok, 0}

  # The protected places are found once for a page, as for a harness whose sessions are files.
  defp page(rows, last, source, opts) do
    opts = Folders.for_scan(opts)
    for(row <- rows |> after_last(last) |> Enum.take(@page), do: row(row, source, opts))
  end

  defp next(rows, last) do
    case rows |> after_last(last) |> Enum.split(@page) do
      {_page, []} -> nil
      {page, _more} -> List.last(page)["id"]
    end
  end

  defp after_last(rows, nil), do: rows
  defp after_last(rows, last), do: Enum.drop_while(rows, &(&1["id"] <= last))

  # The program says of none who has it open, and the harness says what that is worth
  # (`free_known` of `t:FermixCore.Coding.Harness.source/0`). One without a time is as old as
  # this look.
  defp row(said, source, opts) do
    said["cwd"]
    |> Sources.location(source, opts)
    |> Map.merge(%{
      native_id: said["id"],
      title: said["title"],
      agent: source.vendor,
      source: "listed",
      holder: "idle",
      archived: false,
      updated_at: said["updated_at"] || System.os_time(:second)
    })
  end

  @doc """
  Every record of a session, in the order they stand, each with its place (`at`). A session
  the program refuses to open is `:unwritten`. One that takes more than Fermix reads of a
  session is `:history_too_large`, and none of it is given.
  """
  @spec replay(map(), [String.t()], keyword()) ::
          {:ok, [map()]}
          | {:error, :unwritten | :history_too_large | :signed_out | :history_unavailable}
  def replay(%{agent: agent, native_id: id, cwd: cwd}, args, opts)
      when is_binary(id) and is_binary(cwd) and is_list(args) and is_list(opts) do
    asked = %{type: "replay", native_id: id, cwd: cwd}

    with {:ok, program} <- Vendors.binary(agent, opts),
         {:ok, records} <- run(launch(agent, program, args, cwd, opts), opts, &said(&1, asked)) do
      {:ok, Enum.sort_by(records, & &1["at"])}
    else
      {:error, "native_error"} -> {:error, :unwritten}
      {:error, "signed_out"} -> {:error, :signed_out}
      {:error, over} when over in [:output_limit, :rpc_limit] -> {:error, :history_too_large}
      {:error, reason} -> unread(agent, reason)
    end
  end

  defp unread(agent, reason) do
    Logger.warning("The #{agent} CLI did not give a session's history: #{inspect(reason)}")
    {:error, :history_unavailable}
  end

  defp said(conn, asked) do
    with {:ok, last, records, _left} <- ask(conn, asked, @most_bytes) do
      :ok = left_out(conn, last["unread"], "updates of a session")
      {:ok, records}
    end
  end

  # A program may give its list in parts, each asked for with what the last one ended with.
  defp list(conn), do: list(conn, nil, %{rows: [], unread: 0}, @most_bytes, @parts)
  defp list(_conn, _cursor, _said, _left, 0), do: {:error, :list_too_long}

  defp list(conn, cursor, said, left, parts) do
    with {:ok, listed, _none, left} <- ask(conn, %{type: "list", cursor: cursor}, left) do
      unread = listed["unread_rows"] || 0
      :ok = left_out(conn, unread, "rows of the list of sessions")
      said = %{rows: said.rows ++ listed["rows"], unread: said.unread + unread}

      case listed["next"] do
        nil -> {:ok, Map.put(said, :can, listed["can"])}
        next -> list(conn, next, said, left, parts - 1)
      end
    end
  end

  # What its driver could not read, by its kind or its number, for this computer's log.
  defp left_out(_conn, none, _of) when none in [nil, 0, []], do: :ok

  defp left_out(conn, unread, of),
    do: Logger.warning("Code left out #{of} of the #{conn.agent} CLI: #{inspect(unread)}")

  defp launch(agent, program, args, dir, opts) do
    with {:ok, cli} <- Native.plan(agent, program, args, opts) do
      {:ok,
       Native.spec(cli, %{
         id: Protocol.id(),
         vendor: agent,
         mode: "account",
         source: "setup",
         driver: Atom.to_string(Harnesses.fetch!(agent).driver()),
         cwd: dir || cli.env["HOME"],
         max_backlog_bytes: @most_bytes
       })}
    end
  end

  defp run({:error, reason}, _opts, _read), do: {:error, reason}

  defp run({:ok, spec}, opts, read) do
    Native.with_manager(opts, fn worker ->
      with {:ok, stream} <- WorkerManager.start(spec, worker), do: over(stream, spec, read)
    end)
  end

  defp over(stream, spec, read) do
    watch = Process.monitor(stream.host)
    until = System.monotonic_time(:millisecond) + @read_ms

    try do
      read.(%{stream: stream, watch: watch, until: until, agent: spec.vendor})
    after
      closed(Native.close(stream, watch))
    end
  end

  defp closed(:ok), do: :ok

  defp closed({:error, reason}),
    do: Logger.warning("A CLI that was read may still run: #{inspect(reason)}")

  # One thing asked, and every record until the word that ends its answer.
  defp ask(conn, asked, left) do
    with :ok <- Probe.write(conn, Jason.encode!(asked) <> "\n"),
         do: answer(conn, [], [], left)
  end

  # The worker sends one event a line, and a long line in pieces.
  defp answer(%{stream: %{ref: ref} = stream, watch: watch} = conn, records, line, left) do
    receive do
      {:command_host_data, ^ref, piece} when byte_size(piece) <= left ->
        :ok = WorkerManager.ack(stream)
        line = [line, piece]
        left = left - byte_size(piece)

        if String.ends_with?(piece, "\n"),
          do: heard(conn, Jason.decode(line), records, left),
          else: answer(conn, records, line, left)

      {:command_host_data, ^ref, _piece} ->
        {:error, :output_limit}

      {:command_host_exit, ^ref, result} ->
        {:error, Probe.exited(result)}

      {:DOWN, ^watch, :process, _, _} ->
        {:error, :worker_lost}
    after
      max(conn.until - System.monotonic_time(:millisecond), 0) -> {:error, :timeout}
    end
  end

  defp heard(conn, {:ok, %{"type" => "record", "record" => %{} = record}}, records, left),
    do: answer(conn, [record | records], [], left)

  defp heard(_conn, {:ok, %{"type" => type} = last}, records, left)
       when type in ["listed", "replayed"],
       do: {:ok, last, records, left}

  defp heard(conn, {:ok, %{"type" => "error", "code" => code} = failed}, _records, _left) do
    if why = Wire.failure_detail(failed),
      do: Logger.warning("A read of the #{conn.agent} CLI failed #{code}: #{why}")

    {:error, code}
  end

  defp heard(_conn, _other, _records, _left), do: {:error, :invalid_event}
end
