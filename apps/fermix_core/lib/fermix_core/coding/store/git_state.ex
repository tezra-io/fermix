defmodule FermixCore.Coding.Store.GitState do
  @moduledoc """
  The Git state of each session's folder as the computer that runs it last
  read it (`Coding.Executor.Changes`): its branch, short commit, count of
  changed files and linked worktree. Every row and open reads the kept value
  (`read/1`); only the executor reads Git. A value that differs from
  the kept one gives the session a new revision, so its row changes; its
  place in the list (`updated_at`) stays. While Fermix runs a turn in the
  session nothing is kept: Stop, an answer and a steer hold to the revision
  the app last read, and the turn's end reads the state again.
  """
  require Logger
  alias FermixCore.StoreSql, as: DB

  @current """
  SELECT git,EXISTS(SELECT 1 FROM coding_turns v WHERE v.task_id=?1 AND v.ended_at IS NULL
    AND v.intent!='external')
  FROM coding_tasks WHERE task_id=?1 AND home=?2 AND owner=?3
  """
  @save "UPDATE coding_tasks SET git=?4,revision=revision+1 WHERE task_id=?1 AND home=?2 AND owner=?3"

  @type t :: %{
          branch: String.t() | nil,
          commit: String.t() | nil,
          changed: non_neg_integer() | nil,
          worktree: String.t() | nil
        }

  @doc """
  Keep `git` (nil for a folder outside Git) as the state of the owner's task
  `id`: `:changed` when it differs from the kept one, `:same` when not,
  `:held` while Fermix runs a turn there, which keeps nothing.
  """
  @spec save(term(), map(), String.t(), t() | nil) ::
          {:ok, :changed | :same | :held} | {:error, term()}
  def save(conn, %{home: home, owner: owner}, id, git) when is_binary(id) do
    params = [id, home, owner]

    with {:ok, json} <- encode(git),
         {:ok, [[kept, running]]} <- DB.query_all(conn, @current, params) do
      keep(conn, params, {kept, running}, json)
    else
      {:ok, []} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp keep(_conn, _params, {_kept, 1}, _json), do: {:ok, :held}
  defp keep(_conn, _params, {same, 0}, same), do: {:ok, :same}

  defp keep(conn, params, _kept, json),
    do: with(:ok <- DB.execute(conn, @save, params ++ [json]), do: {:ok, :changed})

  @doc "The kept state as a row reads it (`coding_tasks.git`): nil before the first read and outside Git."
  @spec read(String.t() | nil) :: t() | nil
  def read(nil), do: nil

  # Only `save/4` writes the column; a value it could not have written reads
  # as no state, and the log says so.
  def read(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{"branch" => b, "commit" => c, "changed" => n, "worktree" => w}} ->
        %{branch: b, commit: c, changed: n, worktree: w}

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
       when map_size(git) == 4 and text?(branch) and text?(commit) and count?(changed) and
              text?(worktree) do
    fields = [branch: branch, commit: commit, changed: changed, worktree: worktree]
    Jason.encode(Jason.OrderedObject.new(fields))
  end

  defp encode(_git), do: {:error, :invalid_catalog_operation}
end
