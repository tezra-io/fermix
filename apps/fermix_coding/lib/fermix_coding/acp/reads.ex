defmodule FermixCoding.Acp.Reads do
  @moduledoc """
  What is read of an ACP program with no turn: its list of sessions, one page at a time,
  and one session, which the program says again as it loads it. Nothing is prompted on such
  a connection. One read is asked at a time, the next one on the same connection. One that
  loaded a session lists none after it: a program can count a load of its own as a change to
  the session, and give it a time nobody else sees.
  """
  alias FermixCoding.Acp.Records
  alias FermixCoding.Acp.Rpc
  alias FermixCoding.Driver

  # No turn waits on a read and nobody stops one, so it has a bound of its own, the
  # greeting before it included. At the bound it ends as one that failed.
  @read_ms 60_000

  @doc "Takes a read to ask for: what it is, and the end of its time."
  @spec begin(map(), map()) :: {:ok, map(), Driver.action()} | {:error, :invalid_control}
  def begin(%{wants: {:replay, _cwd}}, %{"type" => "list"}), do: {:error, :invalid_control}

  def begin(s, control) when is_map(control) do
    case wanted(control) do
      {:ok, wants, session} ->
        n = s.read + 1
        fresh = %{records: Records.new(), count: 0, unread: [], session: session}
        late = {:after, @read_ms, %{"type" => "late", "read" => n}}
        {:ok, Map.merge(%{s | wants: wants, read: n}, fresh), late}

      :error ->
        {:error, :invalid_control}
    end
  end

  defp wanted(%{"type" => "list"} = control) do
    cursor = control["cursor"]
    if is_nil(cursor) or is_binary(cursor), do: {:ok, {:list, cursor}, nil}, else: :error
  end

  defp wanted(%{"type" => "replay", "native_id" => id, "cwd" => "/" <> _ = cwd})
       when is_binary(id) and id != "",
       do: {:ok, {:replay, cwd}, id}

  defp wanted(_control), do: :error

  @doc "Asks for the read that was taken."
  @spec ask(map()) :: Driver.reply()
  def ask(%{wants: {:list, cursor}} = s) do
    params = if cursor, do: %{"cursor" => cursor}, else: %{}
    Rpc.ask(%{s | stage: :reading}, :list, "session/list", params, "list")
  end

  def ask(%{wants: {:replay, cwd}} = s) do
    params = %{"sessionId" => s.session, "cwd" => cwd, "mcpServers" => []}
    Rpc.ask(%{s | stage: :reading}, :replay, "session/load", params, "load")
  end

  @doc "The time of read `n` is over."
  @spec late(map(), pos_integer()) :: Driver.reply()
  def late(%{read: n, stage: stage} = s, n) when stage in [:greeting, :reading],
    do: Rpc.ended(s, :timeout, "no answer to a read in #{@read_ms} ms")

  def late(s, _n), do: {:ok, s, []}

  @doc """
  What the program said of the session it loads. Each record is said once nothing more can
  come for it, which can be after a later one, and its `at` is where it stands.
  """
  @spec heard(map(), [Records.change()]) :: Driver.reply()
  def heard(s, changes) do
    ended = for {:ended, record} <- changes, do: named(record)
    said = for record <- ended, do: {:event, %{"type" => "record", "record" => record}}
    {:ok, %{s | count: s.count + length(ended)}, said}
  end

  # The owner's messages come with no ID, and a session says the same records in the same
  # order each time, so a message is named by its place.
  defp named(%{"type" => "message", "at" => at} = message),
    do: Map.put_new(message, "id", "message-#{at}")

  defp named(record), do: record

  @doc "The end of a read."
  @spec answered(map(), :list | :replay, map()) :: Driver.reply()
  def answered(s, :list, %{"sessions" => sessions} = result) when is_list(sessions) do
    rows = for session <- sessions, row = row(session), do: row

    listed =
      %{"type" => "listed", "rows" => rows, "can" => s.can}
      |> Rpc.put_any("next", result["nextCursor"])
      |> Rpc.put_any("unread_rows", length(sessions) - length(rows))

    {:ok, %{s | stage: :ready}, [{:event, listed}]}
  end

  def answered(s, :list, _result), do: Rpc.ended(s, :invalid_event, "a list with no sessions")

  def answered(s, :replay, result) do
    case Rpc.session(result, s.session) do
      {:ok, id} -> replayed(s, id)
      {:other, _id} -> Rpc.ended(s, :binding_mismatch, "loaded another session")
      :error -> Rpc.ended(s, :invalid_event, "a load that opened no session")
    end
  end

  defp replayed(s, id) do
    {records, changes} = Records.close(s.records)
    {:ok, s, last} = heard(%{s | records: records}, changes)
    replayed = %{"type" => "replayed", "native_id" => id, "count" => s.count, "can" => s.can}
    {:ok, %{s | stage: :ready}, last ++ [{:event, Rpc.put_any(replayed, "unread", s.unread)}]}
  end

  # A session needs its ID and its folder. Its title and its time may be unsaid.
  defp row(%{"sessionId" => id, "cwd" => "/" <> _ = cwd} = session)
       when is_binary(id) and id != "" do
    title = if is_binary(session["title"]), do: session["title"]
    %{"id" => id, "cwd" => cwd, "title" => title, "updated_at" => time(session["updatedAt"])}
  end

  defp row(_session), do: nil

  defp time(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> DateTime.to_unix(at)
      {:error, _reason} -> nil
    end
  end

  defp time(_none), do: nil
end
