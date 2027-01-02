defmodule FermixCore.Coding.Executor.Rewind do
  @moduledoc """
  Going back to one of the owner's messages, in a session whose harness can
  (`c:FermixCore.Coding.Harness.rewind/0`).

  Nothing is taken back by itself. The owner's next message names an earlier one of theirs that
  opened a turn (`before_item_id`) and goes in where that one stood: in the session, which then
  goes on without what came after, or in a copy of it, which leaves the session whole.
  """
  alias FermixCore.Coding.Executor.Attachments
  alias FermixCore.Coding.Executor.Options
  alias FermixCore.Coding.Harnesses

  @doc """
  The session `task` with the place its next turn starts from (`rewind`), nil for where the
  session stands. A place the turn can't start from refuses it, before anything of it does.
  """
  @spec take(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def take(s, task, %{"intent" => intent, "before_item_id" => item}) when is_map(s) do
    with {:ok, point} <- point(s, task, item),
         :ok <- reached(intent, point),
         do: {:ok, Map.put(task, :rewind, point)}
  end

  def take(s, task, req) when is_map(s) and is_map(req), do: {:ok, Map.put(task, :rewind, nil)}

  defp reached(_intent, %{to: nil}), do: {:error, :rewind_unavailable}
  defp reached("continue", %{itself: false}), do: {:error, :rewind_copy_only}
  defp reached(_intent, _point), do: :ok

  # A copy is made of the session it is a fork of, which the message is in.
  defp point(s, %{agent: agent} = task, item) do
    if Harnesses.can?(agent, :rewind) do
      session = Map.put(task, :native_id, task.native_id || task[:fork_of])
      opts = Keyword.put(Options.vendor_opts(s), :copies, Attachments.copies_dir(s.opts))
      Harnesses.fetch!(agent).rewind_point(session, item, opts)
    else
      {:error, :unsupported_operation}
    end
  end
end
