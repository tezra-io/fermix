defmodule FermixCore.Coding.Store.GitState do
  @moduledoc """
  The Git state of each session's folder as the computer that runs it last
  read it (`Coding.Executor.Changes`): its branch, short commit, count of
  changed files and linked worktree, and the hosted repository it is of, which
  is left out where there is none. Every row and open reads the kept value
  (`read/1`); only the executor reads Git. A value that differs from the
  kept one is a row change (the `coding_tasks` update trigger records it)
  that keeps the session's revision, since only what an action depends on
  moves it, and keeps its place in the list (`updated_at`), even while
  Fermix runs a turn there.
  """
  require Logger
  alias FermixCore.StoreSql, as: DB

  @current "SELECT git FROM coding_tasks WHERE task_id=?1 AND home=?2 AND owner=?3"
  @save "UPDATE coding_tasks SET git=?4 WHERE task_id=?1 AND home=?2 AND owner=?3"
  @fields ~w(branch commit changed worktree repository)a

  @type t :: %{
          required(:branch) => String.t() | nil,
          required(:commit) => String.t() | nil,
          required(:changed) => non_neg_integer() | nil,
          required(:worktree) => String.t() | nil,
          optional(:repository) => String.t()
        }

  @doc """
  Keep `git` (nil for a folder outside Git) as the state of the owner's task
  `id`: `:changed` when it differs from the kept one, `:same` when not.
  """
  @spec save(term(), map(), String.t(), t() | nil) :: {:ok, :changed | :same} | {:error, term()}
  def save(conn, %{home: home, owner: owner}, id, git) when is_binary(id) do
    params = [id, home, owner]

    with {:ok, json} <- encode(git),
         {:ok, [[kept]]} <- DB.query_all(conn, @current, params) do
      keep(conn, params, kept, json)
    else
      {:ok, []} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp keep(_conn, _params, same, same), do: {:ok, :same}

  defp keep(conn, params, _kept, json),
    do: with(:ok <- DB.execute(conn, @save, params ++ [json]), do: {:ok, :changed})

  @doc "The kept state as a row reads it (`coding_tasks.git`): nil before the first read and outside Git."
  @spec read(String.t() | nil) :: t() | nil
  def read(nil), do: nil

  # Only `save/4` writes the column; a value it could not have written reads
  # as no state, and the log says so.
  def read(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{"branch" => b, "commit" => c, "changed" => n, "worktree" => w} = kept} ->
        state = %{branch: b, commit: c, changed: n, worktree: w}
        if name = kept["repository"], do: Map.put(state, :repository, name), else: state

      _unreadable ->
        Logger.warning("A Code session's kept Git state could not be read")
        nil
    end
  end

  defguardp text?(value) when is_binary(value) or is_nil(value)
  defguardp count?(value) when (is_integer(value) and value >= 0) or is_nil(value)

  # One spelling per state, so the kept text compares equal to an equal state.
  defp encode(nil), do: {:ok, nil}

  defp encode(%{branch: branch, commit: commit, changed: changed, worktree: worktree} = git)
       when text?(branch) and text?(commit) and count?(changed) and text?(worktree) do
    fields = for key <- @fields, is_map_key(git, key), do: {key, git[key]}

    if length(fields) == map_size(git) and is_binary(Map.get(git, :repository, "")),
      do: Jason.encode(Jason.OrderedObject.new(fields)),
      else: {:error, :invalid_catalog_operation}
  end

  defp encode(_git), do: {:error, :invalid_catalog_operation}
end
