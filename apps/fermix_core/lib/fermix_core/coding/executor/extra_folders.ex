defmodule FermixCore.Coding.Executor.ExtraFolders do
  @moduledoc """
  The folders a session works in beside its own, for a harness that can
  (`c:FermixCore.Coding.Harness.extra_folders/0`).

  Their owner sends the whole list with a message, as they do a model, and the session keeps
  it until they send another. Only a folder that access for Code covers can be added. One that
  the session has already may stay, such as one a terminal gave it.

  Every turn of such a harness has a list, which is what its program is told and what is looked
  at here. A session that Code has yet to run goes on with the folders its own record tells
  (`c:FermixCore.Coding.Harness.kept_folders/2`), as far as Code can work in them by then. Where
  nothing tells any, its list is empty, and only a harness that takes folders away then has it
  work in its own alone.

  A harness that takes no folder away keeps one from when its program opened the session with it.
  One named with a turn whose program never did is the session's no more than before, or its
  owner could never leave it out again.

  As a turn starts, each folder is looked at as the session's own is. One that is gone, or that
  access no longer covers, refuses the turn and says which one it is, so that no turn runs in
  fewer folders than its list has. The startup files in one are watched and reviewed with
  those of the session's own folder (`Executor.ConfigReview`): a program can load some of them.
  """
  require Logger

  alias FermixCore.Coding.AppWords
  alias FermixCore.Coding.Executor.ConfigReview
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Watcher
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Pages
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig

  # The most folders a list has, as the contract bounds one that is sent.
  @limit 32

  @typedoc "A folder of the list as the turn found it: its handle, its place and its access then."
  @type folder :: %{
          folder_id: String.t(),
          cwd: String.t(),
          root: String.t(),
          approved: boolean(),
          revision: pos_integer()
        }
  @typedoc "What is wrong with a folder of the list, and which one that is."
  @type refusal :: {:extra_folder, atom(), folder_id :: String.t()}

  @doc """
  The session `task` with the folders its next turn has: the list that `req` names, else the one
  the session has (`extra_folders`, nil for a harness that takes none), and each folder of it
  (`extras`) as it is now. `listed` is the list that the session has until the program opened it
  (`Coding.Store.Lifecycle`). Its `vendor_config` has their startup files too from here on, and
  its `fingerprint` is of them all.
  """
  @spec take(map(), map(), map()) :: {:ok, map()} | {:error, refusal() | term()}
  def take(s, %{agent: agent, vendor_config: own} = task, req) when is_map(s) and is_map(req) do
    how = Harnesses.extra_folders(agent)

    with {:ok, {ids, had}} <- list(s, task, req["extra_folders"], how),
         {:ok, extras} <- each(ids || [], &confirmed(s, &1, had)),
         {:ok, files} <- each(extras, &startup_files/1) do
      # One can be the main checkout of the session's own worktree, which is then watched whole.
      files = Enum.reduce(files, own, &Map.merge(&2, &1))
      listed = if match?(%{remove: false}, how), do: had, else: ids
      taken = %{extra_folders: ids, listed: listed, extras: extras, vendor_config: files}
      {:ok, task |> Map.merge(taken) |> Map.put(:fingerprint, Protocol.digest(files))}
    end
  end

  @doc "Whether a turn may start with the startup files of these folders (`ConfigReview.before_launch/2`)."
  @spec before_launch(map(), map()) :: :ok | {:error, refusal() | term()}
  def before_launch(s, %{extras: extras}) when is_map(s) do
    look = fn folder ->
      with :ok <- ConfigReview.before_launch(s, folder.cwd), do: {:ok, folder}
    end

    with {:ok, _reviewed} <- each(extras, look), do: :ok
  end

  @doc """
  The startup files of the folders a turn has, looked at again while it runs: each still where
  it was, and with the access it had or more.
  """
  @spec recheck(map(), map()) :: {:ok, VendorConfig.fingerprint()} | {:error, term()}
  def recheck(s, %{extras: extras}) when is_map(s) do
    case each(extras, &still(s, &1)) do
      {:ok, files} -> {:ok, Enum.reduce(files, %{}, &Map.merge/2)}
      {:error, {:extra_folder, reason, _id}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The startup files of those folders as the turn left them. One that can't be read by then is
  not among them, and its own check says so (`Store.ConfigReview.finish/2`).
  """
  @spec left(map()) :: VendorConfig.fingerprint()
  def left(%{extras: extras}) do
    for folder <- extras, {:ok, files} <- [startup_files(folder)], reduce: %{} do
      all -> Map.merge(all, files)
    end
  end

  @doc """
  `view` with the folders an app shows beside the own one of session or draft `task`, each by
  its handle and name. They are left out for an app that draws none, for a harness that takes
  none, and where the session's own record does not tell them.
  """
  @spec put(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def put(view, s, %{agent: agent} = task) when is_map(view) and is_map(s) do
    if AppWords.draws?(s, :folders) and Harnesses.can?(agent, :extra_folders) do
      with {:ok, folders} <- shown(s, task),
           do: {:ok, if(folders, do: Map.put(view, :extra_folders, folders), else: view)}
    else
      {:ok, view}
    end
  end

  defp shown(s, %{extra_folders: ids}) when is_list(ids) do
    with {:ok, rows} <- each(ids, &row(s, &1)), do: {:ok, Enum.map(rows, &named/1)}
  end

  defp shown(s, task) do
    with {:ok, rows} when is_list(rows) <- kept(s, task), do: {:ok, Enum.map(rows, &named/1)}
  end

  defp named(%{folder_id: id, cwd: cwd, approved: approved}) do
    row = %{folder_id: id, approved: approved}
    if name = Pages.folder_name(cwd), do: Map.put(row, :folder_name, name), else: row
  end

  # The list of the turn, and the folders the session had before it.
  defp list(_s, _task, nil, nil), do: {:ok, {nil, []}}
  defp list(_s, _task, _sent, nil), do: {:error, :folders_unavailable}

  defp list(s, task, nil, _how) do
    with {:ok, had} <- had(s, task), do: {:ok, {had, had}}
  end

  defp list(s, task, sent, how) do
    with {:ok, had} <- had(s, task),
         {:ok, rows} <- each(Enum.uniq(sent), &row(s, &1)),
         ids = for(row <- rows, not VendorConfig.inside?(row.cwd, task.cwd), do: row.folder_id),
         :ok <- removable(had -- ids, how),
         do: {:ok, {ids, had}}
  end

  defp removable([id | _], %{remove: false}), do: {:error, {:extra_folder, :folder_kept, id}}
  defp removable(_left_out, _how), do: :ok

  # What the session, or the one it is a copy of, has worked in so far.
  defp had(_s, %{extra_folders: ids}) when is_list(ids), do: {:ok, ids}

  defp had(s, task) do
    with {:ok, rows} <- kept(s, task), do: {:ok, Enum.map(rows || [], & &1.folder_id)}
  end

  # The folders of a session that has no list yet, nil where nothing tells them. Its harness may
  # keep none with it, and a new session has none.
  defp kept(s, %{agent: agent} = task) do
    native = task[:native_id] || task[:fork_of]

    if is_binary(native) and Harnesses.can?(agent, :kept_folders),
      do: recorded(s, %{task | native_id: native}),
      else: {:ok, []}
  end

  defp recorded(s, %{agent: agent} = session) do
    source = Watcher.source(%{vendor: agent}, Keyword.get(s.opts, :vendor_opts, []))

    case Harnesses.fetch!(agent).kept_folders(source, session) do
      {:ok, nil} -> {:ok, nil}
      {:ok, paths} -> found(s, session, paths)
      {:error, reason} -> {:ok, unread(session, reason)}
    end
  end

  defp unread(%{task_id: task}, reason) do
    Logger.warning(
      "Code cannot read which folders session #{task} works in beside its own: #{inspect(reason)}"
    )

    nil
  end

  # The paths of a record as folders Code knows, of which only one that Code can work in by now
  # counts: nobody chose these here, so none of them refuses a message. One is left out that is
  # gone or can't be read, that Code never opens, or whose access the owner took back. The
  # session's own folder, and one in it, is no other one.
  defp found(s, %{cwd: own}, paths) do
    opts = Folders.for_scan(s.opts)

    folders =
      for path <- paths,
          {:ok, folder} <- [Folders.folder(path, s, opts)],
          not VendorConfig.inside?(folder.cwd, own),
          uniq: true,
          do: folder

    with {:ok, known} <- catalog(s, {:folders, s, Enum.take(folders, @limit)}),
         {:ok, rows} <- known |> Enum.reverse() |> each(&row(s, &1.folder_id)),
         do: {:ok, Enum.filter(rows, &(&1.approved or never_covered?(&1)))}
  end

  # Its row has not moved since Code first saw it.
  defp never_covered?(row), do: not row.approved and row.revision == 1

  # One that access never covered is one the session had before Code saw it, and it may stay.
  # Any other that is not covered lost its access.
  defp confirmed(s, id, had) do
    with {:ok, row} <- row(s, id),
         true <- row.approved or (never_covered?(row) and id in had),
         {:ok, %{folder_id: ^id, root: root}} <- Folders.folder(row.cwd, s, s.opts) do
      {:ok, Map.put(row, :root, root)}
    else
      false -> {:error, :access_required}
      {:ok, _another} -> {:error, :folder_changed}
      {:error, reason} -> {:error, reason}
    end
  end

  defp still(s, folder) do
    with :ok <- Folders.recheck(folder, s, s.opts),
         {:ok, now} <- row(s, folder.folder_id),
         true <- now.approved or now.revision == folder.revision do
      startup_files(folder)
    else
      false -> {:error, :access_changed}
      {:error, reason} -> {:error, reason}
    end
  end

  defp startup_files(%{root: root, cwd: cwd}), do: VendorConfig.project(root, [cwd])

  # What `look` makes of each, in their order. The first refusal ends it, and says whose it is:
  # a word about a folder, and no fault of the store's.
  defp each(all, look) do
    found =
      Enum.reduce_while(all, [], fn one, found ->
        case look.(one) do
          {:ok, made} -> {:cont, [made | found]}
          {:error, reason} -> {:halt, {:error, about(reason, one)}}
        end
      end)

    if is_list(found), do: {:ok, Enum.reverse(found)}, else: found
  end

  defp about(reason, %{folder_id: id}), do: about(reason, id)
  defp about(reason, id) when is_atom(reason) and is_binary(id), do: {:extra_folder, reason, id}
  defp about(reason, _id), do: reason

  defp row(s, id), do: catalog(s, {:folder, s, id})
  defp catalog(s, op), do: MachineStore.operation({:catalog, op}, server: s.store)
end
