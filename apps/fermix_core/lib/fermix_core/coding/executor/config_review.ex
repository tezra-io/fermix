defmodule FermixCore.Coding.Executor.ConfigReview do
  @moduledoc """
  The executor's half of the startup-file check: compare what a lost turn
  left before the next launch in its folder, refuse that launch while a
  check is pending, and show or accept the pending check for one approved
  folder. It reaches the records only through `Harness.MachineStore`; the
  records themselves are `Coding.Store.ConfigReview`.
  """
  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.ConfigReview, as: Records
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig

  @spec before_launch(map(), map()) :: :ok | {:error, term()}
  def before_launch(s, %{root: root}) when is_map(s) and is_binary(root) do
    with {:ok, [_ | _]} <- command(s, {:pending, root}),
         {:ok, compared} <- compare(s.store, root),
         {:ok, records} <- command(s, {:pending, root}) do
      told(s, compared, Records.guard(records))
    else
      {:ok, []} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Whether a copy of a session, which writes nothing, may start in `root`.
  Whoever works there is no reason against it. A startup file is, while it
  holds anything but what the owner reviewed: what a turn that is over left,
  and what one still at work, or lost with its process not yet proven gone,
  has made of it so far, which nobody compares before that turn ends.
  """
  @spec before_copy(map(), String.t()) :: :ok | {:error, term()}
  def before_copy(s, root) when is_map(s) and is_binary(root) do
    with {:ok, compared} <- compare(s.store, root),
         {:ok, checks} <- command(s, {:checks, root}) do
      if Enum.all?(checks, &untouched?/1),
        do: :ok,
        else: told(s, compared, {:error, :vendor_config_changed})
    end
  end

  defp untouched?(["found", _directory, _root, _baseline]), do: false

  defp untouched?(["open", directory, root, baseline]),
    do: files(root, [directory]) == %{directory => baseline}

  # A change just found is news to the rows of every session in the folder.
  defp told(s, n, {:error, :vendor_config_changed} = refusal) when n > 0 do
    :ok = Activity.announce(s, {:coding_index, s.executor_id})
    refusal
  end

  defp told(_s, _none, answer), do: answer

  @doc """
  A turn that got lost (its engine or worker died under it) ended with
  nobody there to compare its startup files. Whatever launches next in
  `root`, a Code turn or a chat's run, compares them first, once the lost
  process is gone: left alone they ask the owner nothing, and a change waits
  for a review as after any turn. Answers how many checks it made.
  """
  @spec compare(GenServer.server(), String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def compare(store, root) when is_binary(root) do
    s = %{store: store}

    with {:ok, lost} <- command(s, {:lost, root}) do
      lost
      |> Enum.group_by(&List.last/1)
      |> Enum.reduce_while({:ok, 0}, &compare_in(s, &1, &2))
    end
  end

  # Read as the folder the lost turn ran in holds them, as before it began: a
  # link that leads out of that folder is no more verified from one around it.
  defp compare_in(s, {root, lost}, {:ok, n}) do
    directories = for [_turn, directory, _root] <- lost, uniq: true, do: directory

    case command(s, {:compared, lost, files(root, directories)}) do
      {:ok, :compared} -> {:cont, {:ok, n + length(lost)}}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp files(root, directories) do
    case VendorConfig.project(root, directories) do
      {:ok, files} -> files
      {:error, reason} -> {:unverified, reason}
    end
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
    # The folder is free again, which is news to the rows of every session in it.
    with {:ok, %{accepted: true}} <- command(s, {:accept, s, root, rows, view}) do
      :ok = Activity.announce(s, {:coding_index, s.executor_id})
      {:ok, %{view | pending: false}}
    end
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
