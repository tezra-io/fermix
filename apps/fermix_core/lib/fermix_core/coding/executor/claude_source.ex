defmodule FermixCore.Coding.Executor.ClaudeSource do
  @moduledoc """
  The sessions Claude Code keeps (`FermixCore.Coding.Harness.Claude`): one transcript
  each, in a folder for each project, which is read here and starts nothing. Only who
  has them open is asked of Claude Code itself.
  """
  require Logger

  alias FermixCore.Coding.Executor.ClaudeHost
  alias FermixCore.Coding.Executor.ClaudeTranscript
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.SessionFile
  alias FermixCore.Coding.Executor.Sources
  alias FermixCore.Coding.Harness

  @doc """
  Every session, and who has it open.

  Claude Code's list of running sessions says who holds each one. A scan that read it
  reads again only the transcripts that changed since it last looked, and the list
  moves every other session's hold, as it does for an open one (`Shown`). Without it
  every transcript is read again, the holds unknown until the list is read again, and
  the list says why it is incomplete.
  """
  @spec scan(map(), Harness.keep(), keyword()) :: {:ok, map()} | {:error, term()}
  def scan(source, keep, opts) when is_map(source) and is_map(keep) and is_list(opts) do
    with {:ok, binary} <- Sources.program("claude", opts) do
      case listed(binary, opts) do
        {:ok, list} ->
          held(source, keep, list, Keyword.put(opts, :claude, binary))

        {:error, why} ->
          Logger.warning("Claude Code's list of running sessions is unreadable: #{inspect(why)}")
          keep.pages.(&page(source, &1, :passive, opts), "agent_list_unavailable")
      end
    end
  end

  defp listed(binary, opts) do
    read_at = Keyword.get(opts, :clock, fn -> System.os_time(:second) end).()
    with {:ok, list} <- ClaudeHost.agents(binary, opts), do: {:ok, {list, read_at}}
  end

  defp held(source, keep, {list, read_at}, opts) do
    # A row's holder is as old as the list: a session Fermix closed since
    # is named there for its own process (`Inventory`).
    fetch = fn cursor ->
      with {:ok, rows, next} <- page(source, cursor, list, opts, keep.settled),
           do: {:ok, Enum.map(rows, &Map.put(&1, :listed_at, read_at)), next}
    end

    with {:ok, result} <- keep.pages.(fetch, nil),
         {:ok, moved} <- holds(keep, {list, read_at}, opts),
         do: {:ok, %{result | changed: result.changed + length(moved)}}
  end

  # A newer list taken in while the scan went on came before the sessions the
  # scan found, so the list is read once more for those. One newer still knew
  # them all.
  defp holds(keep, list, opts) do
    with {:error, :older_list} <- take(keep, list),
         {:ok, list} <- listed(opts[:claude], opts),
         {:error, :older_list} <- take(keep, list),
         do: {:ok, []}
  end

  defp take(keep, {list, read_at}), do: keep.holds.(ClaudeHost.live(list), read_at)

  # A transcript the computer cannot read yet, such as one still being
  # written, is left for the next pass; it never fails the page. `settled`
  # gives the marks of the page's transcripts that need no new look; one
  # whose mark is unchanged is not read.
  @spec page(map(), String.t() | nil, list() | :passive, keyword(), function()) ::
          {:ok, list(), String.t() | nil} | {:error, term()}
  def page(%{dir: dir} = source, cursor, active, opts, settled \\ fn _ -> {:ok, %{}} end)
      when is_binary(dir) and (is_list(active) or active == :passive) and is_function(settled, 1) do
    with {:ok, files} <- files(dir, cursor),
         page = Enum.take(files, 50),
         {:ok, marks} <- settled.(page) do
      opts = Folders.for_scan(opts)
      next = if length(files) > 50, do: Enum.at(files, 49)

      results =
        for path <- page, changed?(path, marks), do: entry(path, source, active, opts)

      rows = for {:ok, row} <- results, do: row
      pending = length(results) - length(rows)
      if pending > 0, do: Logger.debug("Code left #{pending} Claude transcripts pending")
      {:ok, rows, next}
    end
  end

  defp changed?(path, marks) when is_map_key(marks, path) do
    case File.lstat(path, time: :posix) do
      {:ok, stat} -> SessionFile.stamp(stat) != marks[path]
      {:error, _} -> true
    end
  end

  defp changed?(_path, _marks), do: true

  @doc "The transcripts after `cursor`, 51 at most."
  @spec files(String.t(), String.t() | nil) :: {:ok, [String.t()]} | {:error, term()}
  def files(dir, cursor) when is_binary(dir) and (is_nil(cursor) or is_binary(cursor)) do
    case File.ls(dir) do
      {:ok, names} ->
        files =
          names
          # The cursor is a path. Include its separator when sorting prefix siblings.
          |> Enum.sort_by(&(&1 <> "/"))
          |> Stream.flat_map(&project_files(dir, &1))
          |> Stream.filter(&(is_nil(cursor) or &1 > cursor))
          |> Enum.take(51)

        {:ok, files}

      {:error, :enoent} ->
        {:ok, []}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp project_files(dir, project) do
    folder = Path.join(dir, project)

    with {:ok, %{type: :directory}} <- File.lstat(folder), {:ok, names} <- File.ls(folder) do
      for name <- Enum.sort(names), SessionFile.name?(name), do: Path.join(folder, name)
    else
      _ -> []
    end
  end

  @doc "What one transcript says of its session, held as the list `active` says."
  @spec entry(String.t(), map(), list() | :passive, keyword()) ::
          {:ok, map()} | {:error, term()}
  def entry(path, source, active, opts)
      when is_binary(path) and is_map(source) and (is_list(active) or active == :passive) do
    with {:ok, header} <- ClaudeTranscript.header(path) do
      {holder, quiet} = holder(active, header.native_id)
      attrs = %{holder: holder, quiet: quiet, agent: "claude", archived: false}
      {:ok, header |> Map.merge(Sources.location(header.cwd, source, opts)) |> Map.merge(attrs)}
    end
  end

  @doc "What these transcripts say now. Who has their sessions open is not asked."
  @spec refresh(map(), [{String.t(), String.t()}], keyword()) :: {:ok, [map()]}
  def refresh(source, files, opts) when is_map(source) and is_list(files) and is_list(opts) do
    results = for {path, _mark} <- files, do: entry(path, source, :passive, opts)
    {:ok, for({:ok, row} <- results, do: row)}
  end

  defp holder(:passive, _id), do: {nil, nil}

  # Claude Code lists every live process on this computer, so a session it
  # does not list is held by none and can be resumed, and one another app has
  # open takes no turn (`Store.Pages.hold/1`). The resume itself still confirms
  # that no other app has it right before sending (`ClaudeHost.claim/4`).
  defp holder(active, id) do
    case Map.get(ClaudeHost.live(active), id) do
      nil -> {"idle", false}
      :working -> {"external", false}
      :quiet -> {"external", true}
    end
  end
end
