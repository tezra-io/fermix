defmodule FermixCore.Coding.Pages do
  @moduledoc "Owner and profile scoped list pages. A change invalidates an old cursor explicitly."
  alias FermixCore.Coding.Protocol
  alias FermixCore.Memory.Repo.KeptSql, as: DB

  @tables """
  FROM coding_tasks t JOIN coding_threads h ON h.thread_id=t.primary_thread
  JOIN coding_sources s ON s.home=t.home AND s.owner=t.owner AND s.vendor=h.vendor AND s.account_id=h.account_id
  LEFT JOIN coding_project_roots r ON r.home=t.home AND r.owner=t.owner AND r.folder_id=t.folder_id
  LEFT JOIN coding_turns v ON v.task_id=t.task_id AND v.seq=(
    SELECT MAX(seq) FROM coding_turns WHERE task_id=t.task_id)
  """

  @spec page(term(), map(), map()) :: {:ok, map()} | {:error, term()}
  def page(conn, %{home: home, owner: owner} = scope, query) when is_map(query) do
    limit = Map.get(query, :limit, 50)
    filters = Map.take(query, [:project_id, :archived, :filter, :search])
    key = Protocol.digest(%{home: home, owner: owner, filters: filters})

    with true <- limit in 1..50,
         {:ok, [[rev, secret]]} <-
           DB.query_all(conn, "SELECT revision,secret FROM coding_index", []),
         {:ok, offset} <- offset(query[:cursor], rev, secret, key),
         {:ok, rows} <- rows(conn, scope, filters, offset, limit) do
      next = if length(rows) > limit, do: token(rev, offset + limit, secret, key)

      {:ok,
       %{revision: rev, rows: rows |> Enum.take(limit) |> Enum.map(&view/1), next_cursor: next}}
    else
      false -> {:error, :invalid_limit}
      {:error, reason} -> {:error, reason}
      {:ok, _} -> {:error, :invalid_index}
    end
  end

  defp rows(conn, scope, query, offset, limit) do
    sql = """
    SELECT t.task_id,t.revision,t.title,t.folder_id,t.project_id,t.updated_at,t.pinned,t.archived,
      h.vendor,h.model,h.source,h.holder,CASE WHEN s.coverage='missing' THEN 0 ELSE r.approved END,
      r.revision,CASE WHEN s.coverage='missing' THEN 'unavailable' ELSE v.status END,
      (SELECT COUNT(*) FROM coding_threads x WHERE x.task_id=t.task_id AND x.role!='primary')
    #{@tables}
    WHERE t.home=?1 AND t.owner=?2 AND s.coverage!='checking' AND (?3 IS NULL OR t.project_id=?3) AND t.archived=?4
      AND (?5 IS NULL OR instr(lower(t.title),lower(?5))>0)
      AND (?6 IS NULL OR (?6='ungrouped' AND t.project_id IS NULL) OR (?6='pinned' AND t.pinned=1) OR (?6='attention' AND v.status='needs_input') OR
        (?6='active' AND (h.holder='external' OR v.status IN ('reserved','dispatching','running','needs_input','stopping'))))
    ORDER BY CASE WHEN v.status='needs_input' THEN 0 ELSE 1 END,t.pinned DESC,t.updated_at DESC,t.task_id
    LIMIT ?7 OFFSET ?8
    """

    archived = if query[:archived], do: 1, else: 0

    DB.query_all(conn, sql, [
      scope.home,
      scope.owner,
      query[:project_id],
      archived,
      query[:search],
      query[:filter],
      limit + 1,
      offset
    ])
  end

  defp view([
         id,
         rev,
         title,
         folder,
         project,
         updated,
         pinned,
         archived,
         agent,
         model,
         source,
         holder,
         allowed,
         folder_rev,
         status,
         children
       ]) do
    %{
      task_id: id,
      revision: rev,
      title: title,
      folder_id: folder,
      project_id: project,
      updated_at: updated,
      pinned: pinned == 1,
      archived: archived == 1,
      agent: agent,
      model: model,
      source: source,
      holder: holder,
      restricted: allowed != 1,
      folder_revision: folder_rev,
      status: status || holder,
      children: children
    }
  end

  @doc "Local lookup only. Native IDs, paths and handles never form the companion response."
  @spec details(term(), map(), String.t()) :: {:ok, map()} | {:error, term()}
  def details(conn, scope, id) when is_map(scope) and is_binary(id) do
    sql = """
    SELECT CASE WHEN s.coverage IN ('checking','missing') THEN 0 ELSE r.approved END,t.task_id,t.revision,t.title,t.folder_id,t.project_id,t.worktree_root,r.root,
      h.thread_id,h.vendor,h.account_id,h.native_id,h.model_provider,h.model,h.mode,h.source,h.holder,
      h.source_path,v.status,s.generation,h.effective,v.failure,v.observed_model,v.started_at,v.last_activity,v.ended_at,t.source_task,t.source_revision,t.artifact_id,t.purpose,h.notify_turn
    #{@tables}
    WHERE t.home=? AND t.owner=? AND t.task_id=?
    """

    case DB.query_all(conn, sql, [scope.home, scope.owner, id]) do
      {:ok, [[1 | row]]} -> {:ok, details_map(row)}
      {:ok, [_]} -> {:error, :access_required}
      {:ok, []} -> {:error, :not_authorized}
      {:error, reason} -> {:error, reason}
    end
  end

  defp details_map(row) do
    keys =
      ~w(task_id revision title folder_id project_id root cwd thread_id agent account_id native_id
       model_provider model mode source holder source_path status generation effective failure observed_model started_at last_activity ended_at source_task source_revision spec_id purpose notify_turn)a

    fields = Map.new(Enum.zip(keys, row))
    fields = Map.put(fields, :notify_when_finished, is_binary(fields.notify_turn))

    case fields.effective && Jason.decode(fields.effective) do
      {:ok, policy} when is_map(policy) -> %{fields | effective: policy}
      _ -> %{fields | effective: nil}
    end
  end

  defp token(rev, offset, secret, scope) do
    page = <<rev::64, offset::64>>
    mac = :crypto.mac(:hmac, :sha256, secret, [scope, page])
    Base.url_encode64(page <> mac, padding: false)
  end

  defp offset(nil, _, _, _), do: {:ok, 0}

  defp offset(encoded, rev, secret, scope)
       when is_binary(encoded) and byte_size(encoded) <= 128 do
    with {:ok, <<^rev::64, n::64, _mac::binary-size(32)>>} <-
           Base.url_decode64(encoded, padding: false),
         true <- :crypto.hash_equals(encoded, token(rev, n, secret, scope)) do
      {:ok, n}
    else
      _ -> {:error, :stale_page}
    end
  end

  defp offset(_bad, _, _, _), do: {:error, :stale_page}
end
