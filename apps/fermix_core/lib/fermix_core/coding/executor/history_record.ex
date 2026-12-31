defmodule FermixCore.Coding.Executor.HistoryRecord do
  @moduledoc """
  One record of a session's history as an app reads it. What it says, its harness's driver
  answers (`FermixCoding.Driver`). What is added here holds for every harness: a warning's
  sentence, and the handles by which an app opens what a step printed, or the whole change
  of a file, of which the step shows a part. A handle names where the record is and what
  it said, so that a record that says something else by then is not given for it.
  """
  alias FermixCoding.Change
  alias FermixCore.Coding.Executor.Files
  alias FermixCore.Coding.Executor.Reference
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol

  @most_bytes 1_048_576

  @typedoc "Where a harness finds the record again, in a form of its own that JSON can hold."
  @type place :: term()
  @typedoc "What an app opens of a step: the step's ID, with the bytes."
  @type opened :: {String.t(), binary()}

  @doc """
  The items of `record`, which stands at `place` in the history of `task`: a session, with
  what its reader is (`FermixCore.Coding.Executor.History`).
  """
  @spec items(map(), map(), place()) :: [map()]
  def items(task, record, place) when is_map(task) and is_map(record) do
    driver = driver(task)
    of = %{copies: task.copies, dir: task.cwd}

    case record |> driver.items(task.audience, of) |> Enum.map(&Protocol.worded/1) do
      [item] ->
        step = driver.step(record, task.cwd)
        [item |> output_handle(task, step, place) |> change_handles(task, step, place)]

      items ->
        items
    end
  end

  @doc "What the step that `record` ends printed, nil where nothing can be opened."
  @spec output(map(), map()) :: opened() | nil
  def output(task, record) when is_map(task) and is_map(record),
    do: record |> driver(task).step(task.cwd) |> printed()

  @doc "The whole change of the file `n` among those that `record` says a step changed."
  @spec change(map(), map(), non_neg_integer()) :: opened() | nil
  def change(task, record, n) when is_map(task) and is_map(record) and is_integer(n) do
    with %{changes: files} = step <- driver(task).step(record, task.cwd),
         do: diff(step, Enum.at(files, n))
  end

  defp driver(%{agent: agent}), do: Harnesses.fetch!(agent).driver()

  defp output_handle(item, task, step, place) do
    case handle(task, place, printed(step), %{}) do
      nil -> item
      id -> Map.put(item, :output_id, id)
    end
  end

  # A file a step shows only a part of opens whole. The step names its first
  # files in their order (`Change.shown/1`).
  defp change_handles(%{change: change} = item, task, step, place) do
    files =
      for {{shown, file}, n} <- change.files |> Enum.zip(step.changes) |> Enum.with_index() do
        id = if shown[:more], do: handle(task, place, diff(step, file), %{file: n})
        if id, do: Map.put(shown, :file_id, id), else: shown
      end

    %{item | change: %{change | files: files}}
  end

  defp change_handles(item, _task, _step, _place), do: item

  # Names a part of a native record by where it is and what it said.
  defp handle(_task, _place, nil, _part), do: nil

  defp handle(task, place, {item, bytes}, part) do
    said = %{position: place, item: item, sha: Files.sha256(bytes), helper: task.helper}
    id = Reference.issue(task.reference, Map.merge(said, part))
    if byte_size(id) <= 2048, do: id
  end

  defp printed(nil), do: nil
  defp printed(%{id: id, output: bytes}), do: text(id, bytes)

  defp diff(_step, nil), do: nil
  defp diff(%{id: id}, file), do: text(id, Change.diff(file))

  defp text(id, bytes)
       when is_binary(id) and is_binary(bytes) and byte_size(bytes) in 1..@most_bytes do
    if String.valid?(bytes) and not String.contains?(bytes, <<0>>), do: {id, bytes}
  end

  defp text(_, _), do: nil
end
