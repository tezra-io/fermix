defmodule FermixCore.Coding.ReviewStore do
  @moduledoc "A review is an attributed child of an existing task. It never becomes the primary thread."
  alias FermixCore.Coding.Native
  alias FermixCore.Memory.Repo.KeptSql, as: DB

  @spec execute(term(), tuple()) :: {:ok, term()} | {:error, term()}
  def execute(conn, {:source, task, id}) when is_map(task) and is_binary(id) do
    sql = """
    SELECT 1 FROM coding_turns v JOIN coding_tasks t ON t.task_id=v.task_id
    WHERE v.task_id=? AND v.turn_id=? AND v.thread_id=t.primary_thread AND v.status='completed'
      AND t.revision=? AND NOT EXISTS(SELECT 1 FROM coding_turns a WHERE a.task_id=t.task_id AND a.ended_at IS NULL)
    """

    case DB.query_all(conn, sql, [task.task_id, id, task.revision]) do
      {:ok, [[1]]} -> {:ok, :settled}
      {:ok, _} -> {:error, :review_unavailable}
      {:error, why} -> {:error, why}
    end
  end

  def execute(conn, {:read, task, id}) when is_map(task) and is_binary(id) do
    sql = """
    SELECT r.source_turn,r.base,r.manifest,r.fingerprint,r.findings,h.vendor,h.model,v.status
    FROM coding_reviews r JOIN coding_threads h ON h.thread_id=r.review_id
    JOIN coding_turns v ON v.thread_id=r.review_id WHERE h.task_id=? AND h.thread_id=? AND h.role='review'
    """

    with {:ok, [[parent, base, files, digest, body, vendor, model, status]]} <-
           DB.query_all(conn, sql, [task.task_id, id]),
         {:ok, manifest} when is_list(manifest) <- Jason.decode(files),
         {:ok, findings} when is_list(findings) <- Jason.decode(body || "[]") do
      items =
        for %{"text" => text, "id" => key} <- findings,
            do: %{id: key, text: text, anchor: anchor(text, manifest), severity: severity(text)}

      {:ok,
       %{
         review_id: id,
         task_id: task.task_id,
         base: base,
         manifest: manifest,
         fingerprint: digest,
         source_turn_id: parent,
         agent: vendor,
         model: model,
         status: status,
         findings: items
       }}
    else
      _ -> {:error, :unknown_review}
    end
  end

  defp anchor(text, manifest) do
    Regex.scan(~r/:([1-9][0-9]{0,7})\b/, text, return: :index)
    |> Enum.find_value(fn [{at, _}, {start, len}] ->
      prefix = binary_part(text, 0, at)

      with %{"name" => file} <- Enum.find(manifest, &cited?(prefix, &1["name"])) do
        %{file: file, line: String.to_integer(binary_part(text, start, len))}
      end
    end)
  end

  defp cited?(prefix, name) when is_binary(name) and name != "" do
    offset = byte_size(prefix) - byte_size(name)

    String.ends_with?(prefix, name) and
      (offset == 0 or :binary.at(prefix, offset - 1) in ~c" \t\n\r`'\"([<")
  end

  defp cited?(_, _), do: false

  defp severity(text) do
    case Regex.run(~r/\[(P[0-3])\]/, text) do
      [_, level] -> level
      _ -> nil
    end
  end

  @spec check(term(), map()) :: :ok | {:error, term()}
  def check(conn, %{review: _, source_turn_id: id} = c) do
    with {:ok, :settled} <-
           execute(conn, {:source, %{task_id: c.task_id, revision: c.expected_rev}, id}),
         do: :ok
  end

  def check(_, _), do: {:error, :review_unavailable}

  @spec begin(term(), map()) :: :ok | {:error, term()}
  def begin(conn, %{review: r} = c) do
    sql =
      "INSERT INTO coding_reviews(review_id,source_turn,base,manifest,fingerprint) VALUES(?,?,?,?,?)"

    DB.execute(conn, sql, [
      c.holder,
      c.source_turn_id,
      r.base,
      Jason.encode!(r.files),
      r.fingerprint
    ])
  end

  @spec finish(term(), map(), String.t()) :: :ok | {:error, term()}
  def finish(conn, %{action: "review_once", finding: text} = r, "completed")
      when is_binary(text) and text != "" do
    findings =
      for part <- String.split(text, "\n\n", parts: 16, trim: true),
          do: %{id: Native.id(), text: part}

    DB.execute(conn, "UPDATE coding_reviews SET findings=? WHERE review_id=?", [
      Jason.encode!(findings),
      r.thread_id
    ])
  end

  def finish(_conn, _r, _status), do: :ok
end
