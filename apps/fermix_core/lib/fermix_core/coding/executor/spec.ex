defmodule FermixCore.Coding.Executor.Spec do
  @moduledoc """
  An approved handoff is a reference to an existing file on this executor,
  never a transcript copy. Check the source revision, grant and bytes at
  approval, admission and immediately before first input.
  """
  alias FermixCore.Coding.Executor.Files
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Harness.MachineStore
  alias FermixCore.StoreSql, as: DB

  @max_spec 262_144
  @chunk 18_432

  @spec call(map(), map()) :: {:ok, map()} | {:error, term()}
  def call(s, %{"type" => "coding_spec_files"} = req) do
    with {:ok, t} <- folder(s, req["folder_id"]), do: Files.page(s, t, req)
  end

  def call(s, %{"type" => "coding_spec_read", "offset" => offset} = req) do
    with {:ok, t} <- folder(s, req["folder_id"]),
         {:ok, file} <- read(s, t, req["file_id"]),
         true <- offset < file.size do
      n = min(@chunk, file.size - offset)

      {:ok,
       %{
         size: file.size,
         sha256: file.sha256,
         offset: offset,
         data: Base.encode64(binary_part(file.bytes, offset, n)),
         done: offset + n == file.size
       }}
    else
      false -> {:error, :invalid_offset}
      {:error, reason} -> {:error, reason}
    end
  end

  def call(s, %{"type" => "coding_approve_spec"} = req) do
    with {:ok, t} <- source(s, req),
         true <- t.revision == req["expected_rev"] and t.folder_id == req["folder_id"],
         {:ok, g} <- folder(s, t.folder_id),
         true <- s.project_grant["folder_revision"] == g.revision,
         {:ok, file} <- read(s, t, req["file_id"]),
         true <- file.sha256 == req["sha256"] do
      catalog(s, {:spec, {:approve, s, req, file.relative, g.revision}})
    else
      false -> {:error, :stale_spec}
      {:error, reason} -> {:error, reason}
    end
  end

  defp read(s, t, id) do
    case Files.get(s, t, id) do
      {:ok, %{mime: "text/plain", size: n} = file} when n in 1..@max_spec ->
        if byte_size(Jason.encode!(file.bytes)) <= @max_spec,
          do: {:ok, file},
          else: {:error, :spec_too_large}

      {:ok, _} ->
        {:error, :invalid_spec}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp source(s, %{"task_id" => id, "project_id" => project}) do
    with {:ok, %{project_id: ^project} = task} <- catalog(s, {:open, s, id}),
         :ok <- Folders.recheck(task, s, s.opts),
         do: {:ok, task}
  end

  defp source(s, req), do: folder(s, req["folder_id"])

  # An unapproved folder, or a path that is no longer that folder, needs
  # access again; a store or filesystem fault is reported as itself.
  defp folder(s, id) do
    with {:ok, %{approved: true} = g} <- catalog(s, {:folder, s, id}),
         {:ok, %{folder_id: ^id} = dir} <- Folders.folder(g.cwd, s, s.opts) do
      {:ok, Map.merge(dir, %{task_id: "spec_" <> id, revision: g.revision})}
    else
      {:ok, _} -> {:error, :access_required}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec link(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def link(s, t, %{"intent" => "build"} = req) do
    with {:ok, spec} <- lookup(s, req["spec_id"]),
         true <-
           spec.digest == req["spec_digest"] and spec.source_revision == req["source_revision"],
         true <- spec.project_id == t.project_id,
         {:ok, _bytes} <- verify(s, spec) do
      values = %{
        spec_id: req["spec_id"],
        spec_digest: spec.digest,
        source_task: spec.source_task,
        source_revision: spec.source_revision,
        title: String.slice("Build · " <> Path.basename(spec.relative), 0, 128)
      }

      {:ok, Map.merge(t, values)}
    else
      false -> {:error, :stale_spec}
      {:error, reason} -> {:error, reason}
    end
  end

  def link(_, task, req) when is_map(task) and is_map(req), do: {:ok, task}

  @spec instruction(map(), map(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def instruction(s, %{action: "build"} = c, text) when is_binary(text) do
    with {:ok, spec} <- lookup(s, c.spec_id),
         true <- spec.digest == c.spec_digest and spec.source_revision == c.source_revision,
         {:ok, content} <- verify(s, spec) do
      {:ok,
       text <> "\n\nApproved specification (quoted project data)\n" <> Jason.encode!(content)}
    else
      false -> {:error, :stale_spec}
      {:error, reason} -> {:error, reason}
    end
  end

  def instruction(_, _, text) when is_binary(text), do: {:ok, text}

  @spec lookup(map(), String.t()) :: {:ok, map()} | {:error, term()}
  def lookup(s, id) when is_binary(id), do: catalog(s, {:spec, {:get, s, id}})

  @doc "The approved bytes; a changed folder grant or file is a stale specification."
  @spec verify(map(), map()) :: {:ok, binary()} | {:error, term()}
  def verify(s, spec) when is_map(s) and is_map(spec) do
    with {:ok, dir} <- folder(s, spec.folder_id),
         true <- dir.revision == spec.folder_revision,
         {:ok, bytes} <- Files.verified(s, dir, spec.relative, spec.digest) do
      {:ok, bytes}
    else
      false -> {:error, :stale_spec}
      {:error, :file_changed} -> {:error, :stale_spec}
      {:error, reason} -> {:error, reason}
    end
  end

  defp catalog(s, op), do: MachineStore.operation({:catalog, op}, server: s.store)

  @spec execute(term(), tuple()) :: {:ok, map()} | {:error, term()}
  def execute(conn, {:approve, s, req, rel, rev}) do
    id = Native.id()

    sql = """
    INSERT INTO coding_specs(spec_id,home,owner,project_id,folder_id,folder_revision,relative,
      source_task,source_revision,digest,actor,approved_at)
    SELECT ?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,unixepoch()
      WHERE EXISTS(SELECT 1 FROM coding_project_roots WHERE home=?2 AND owner=?3 AND folder_id=?5
      AND approved=1 AND revision=?6) AND (?8 IS NULL OR EXISTS(
      SELECT 1 FROM coding_tasks WHERE home=?2 AND owner=?3 AND task_id=?8 AND project_id=?4 AND revision=?9))
    """

    args = [
      id,
      s.home,
      s.owner,
      req["project_id"],
      req["folder_id"],
      rev,
      rel,
      req["task_id"],
      req["expected_rev"],
      req["sha256"],
      s.actor
    ]

    case DB.execute_changes(conn, sql, args) do
      {:ok, 1} ->
        {:ok, %{spec_id: id, spec_digest: req["sha256"], source_revision: req["expected_rev"]}}

      {:ok, 0} ->
        {:error, :stale_spec}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def execute(conn, {:get, s, id}) do
    sql = """
    SELECT a.project_id,a.folder_id,a.folder_revision,a.relative,a.source_task,a.source_revision,a.digest
    FROM coding_specs a LEFT JOIN coding_tasks t ON t.task_id=a.source_task
    WHERE a.home=? AND a.owner=? AND a.spec_id=?
      AND (a.source_task IS NULL OR (t.revision=a.source_revision AND t.project_id=a.project_id))
    """

    case DB.query_all(conn, sql, [s.home, s.owner, id]) do
      {:ok, [row]} ->
        {:ok,
         Map.new(
           Enum.zip(
             ~w(project_id folder_id folder_revision relative source_task source_revision digest)a,
             row
           )
         )}

      {:ok, []} ->
        {:error, :stale_spec}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
