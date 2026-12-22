defmodule FermixCore.Coding.Executor.ConfigReview do
  @moduledoc """
  The executor's half of the startup-file check: refuse a launch while a
  check is pending, and show or accept the pending check for one approved
  folder. It reaches the records only through `Harness.MachineStore`; the
  records themselves are `Coding.Store.ConfigReview`.
  """
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.ConfigReview, as: Records
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig

  @spec before_launch(map(), map()) :: :ok | {:error, term()}
  def before_launch(s, %{root: root} = task) when is_map(s) and is_binary(root) do
    with {:ok, records} <- command(s, {:pending, root, task[:thread_id]}),
         do: Records.guard(records)
  end

  @spec call(map(), map()) :: {:ok, map()} | {:error, term()}
  def call(s, %{"folder_id" => id} = req) when is_map(s) and is_binary(id) do
    with {:ok, %{approved: true} = folder} <-
           MachineStore.operation({:catalog, {:folder, s, id}}, server: s.store),
         {:ok, %{folder_id: ^id} = dir} <- Folders.folder(folder.cwd, s, s.opts),
         {:ok, rows} <- command(s, {:pending, dir.root}),
         {:ok, review} <- prepare(s, folder, dir.root, rows),
         true <- s.authorized?.() do
      decide(s, dir.root, review, req)
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :access_required}
    end
  end

  defp command(s, op), do: MachineStore.operation({:config_review, op}, server: s.store)

  defp prepare(s, folder, root, rows) do
    if Enum.any?(rows, &(&1["state"] == "watching")) do
      {:error, :workspace_locked}
    else
      summarize(s, folder, root, rows)
    end
  end

  defp summarize(s, folder, root, rows) do
    directories = rows |> Enum.map(& &1["directory"]) |> Enum.uniq()

    with {:ok, current} <- VendorConfig.project(root, directories) do
      review(s, folder, root, rows, current)
    end
  end

  defp review(s, folder, root, rows, current) do
    changes = Enum.flat_map(rows, &changes(&1, current, root)) |> Enum.uniq() |> Enum.sort()
    principal = Map.take(s, [:actor, :owner, :home, :executor_id, :binding_revision])

    input = %{
      principal: principal,
      folder: folder.folder_id,
      grant: folder.revision,
      records: rows,
      current: current
    }

    view = %{
      folder_id: folder.folder_id,
      revision: folder.revision,
      pending: rows != [],
      changes: changes,
      digest: Protocol.digest(input)
    }

    if byte_size(Jason.encode!(view)) <= 28_000,
      do: {:ok, %{rows: rows, view: view}},
      else: {:error, :config_too_large}
  end

  defp changes(%{"directory" => dir, "baseline" => baseline, "source" => source}, current, root) do
    before =
      if source == "code",
        do: baseline,
        else: Map.new(baseline, fn {key, c} -> {key, c["before"]} end)

    now = if source == "code", do: current[dir], else: Map.take(current[dir], Map.keys(before))

    for name <- Enum.uniq(Map.keys(before) ++ Map.keys(now)), before[name] != now[name] do
      relative = Path.relative_to(Path.join(dir, name), root)

      path =
        if String.starts_with?(name, ".agents/"),
          do: Path.relative_to(Path.join(dir, ".agents"), root),
          else: relative

      %{name: path, change: difference(before[name], now[name]), source: source}
    end
  end

  defp difference(nil, _), do: "created"
  defp difference(_, nil), do: "removed"
  defp difference(_, _), do: "modified"

  defp decide(s, root, %{rows: [_ | _] = rows, view: %{changes: []} = view}, %{
         "type" => "coding_configuration"
       }) do
    with {:ok, %{accepted: true}} <- command(s, {:accept, s, root, rows, view}),
         do: {:ok, %{view | pending: false}}
  end

  defp decide(_, _, review, %{"type" => "coding_configuration"}), do: {:ok, review.view}

  defp decide(s, root, %{rows: rows, view: v}, %{"type" => "coding_acknowledge"} = req) do
    cond do
      v.revision != req["expected_rev"] -> {:error, {:stale_revision, v.revision}}
      rows == [] or v.digest != req["digest"] -> {:error, :stale_config}
      true -> command(s, {:accept, s, root, rows, v})
    end
  end
end
