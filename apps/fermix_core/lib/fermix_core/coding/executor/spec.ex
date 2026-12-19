defmodule FermixCore.Coding.Executor.Spec do
  @moduledoc """
  An approved handoff is a reference to an existing file on this executor,
  never a transcript copy. Check the source revision, grant and bytes at
  approval, admission and immediately before first input. The records
  are `Coding.Store.Spec`, reached through `Harness.MachineStore`.
  """
  alias FermixCore.Coding.Executor.Files
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Harness.MachineStore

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
    with {:ok, task} <- catalog(s, {:open, s, id}),
         :ok <- same_project(task, project),
         :ok <- Folders.recheck(task, s, s.opts),
         do: {:ok, task}
  end

  defp source(s, req), do: folder(s, req["folder_id"])

  @doc "Whether `item`, a session or a specification, belongs to `project`."
  @spec same_project(map(), term()) :: :ok | {:error, :wrong_project}
  def same_project(%{project_id: project}, project), do: :ok
  def same_project(item, _project) when is_map(item), do: {:error, :wrong_project}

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
         :ok <- same_project(spec, t.project_id),
         true <-
           spec.digest == req["spec_digest"] and spec.source_revision == req["source_revision"],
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
end
