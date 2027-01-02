defmodule FermixCore.Coding.Executor.Rewind do
  @moduledoc """
  Going back to one of the owner's messages, in a session whose harness can
  (`c:FermixCore.Coding.Harness.rewind/0`).

  Nothing is taken back by itself. The owner's next message names an earlier one of theirs that
  opened a turn (`before_item_id`) and goes in where that one stood: in the session, which then
  goes on without what came after, or in a copy of it, which leaves the session whole.

  Some harnesses keep the files too (`c:FermixCore.Coding.Harness.rewind_files/4`). Those go back
  in a turn of their own (`restore_files`), which leaves the conversation as it is.
  """
  require Logger

  alias FermixCoding.Change
  alias FermixCore.Coding.Executor.Attachments
  alias FermixCore.Coding.Executor.Options
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Harness.Vendors

  # How many of the files that would change an answer names.
  @names 200

  @doc """
  What going back to the message `item` of session `task` would take, as it stands now: whether
  the session itself can, or a copy of it alone (`conversation`), how many of the owner's turns
  would go, and the files that would change. It changes nothing and is not kept.
  """
  @spec look(map(), map(), String.t()) :: {:ok, map()} | {:error, term()}
  def look(_s, %{native_id: nil}, _item), do: {:error, :missing_native_session}

  def look(s, task, item) when is_map(s) and is_binary(item) do
    with {:ok, point} <- point(s, task, item),
         {:ok, files} <- files(s, task, point),
         do: {:ok, %{conversation: conversation(point), turns: point.turns, files: files}}
  end

  defp conversation(%{to: nil}), do: nil
  defp conversation(%{itself: true}), do: "itself"
  defp conversation(_point), do: "copy"

  defp files(s, %{agent: agent} = task, %{message: id}) do
    if Harnesses.can?(agent, :rewind_files) do
      opts = Options.vendor_opts(s)

      with {:ok, program} <- Vendors.binary(agent, opts),
           do: agent |> Harnesses.fetch!() |> asked(task, program, id, opts)
    else
      {:ok, nil}
    end
  end

  defp asked(harness, task, program, id, opts) do
    case harness.rewind_files(task, program, id, opts) do
      {:ok, found} ->
        {:ok, named(found, task.cwd)}

      {:error, :unavailable} ->
        {:ok, %{unavailable: true}}

      {:error, {step, reason}} ->
        Logger.warning(
          "#{harness.label()} did not say which files would go back, at #{step}: #{inspect(reason)}"
        )

        {:error, :request_failed}
    end
  end

  defp named(%{changed: paths} = found, dir) do
    {shown, rest} = Enum.split(paths, @names)
    %{found | changed: Enum.map(shown, &Change.named(&1, dir))} |> Map.put(:more, length(rest))
  end

  @doc """
  The session `task` with the place its next turn starts from (`rewind`), nil for where the
  session stands. A place the turn can't start from refuses it, before anything of it does.
  A turn that gives files back starts where the session stands, and has the message they are
  taken from.
  """
  @spec take(map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def take(s, task, %{"intent" => intent, "before_item_id" => item}) when is_map(s) do
    with {:ok, point} <- point(s, task, item),
         {:ok, place} <- reached(intent, point),
         do: {:ok, Map.put(task, :rewind, place)}
  end

  def take(s, task, req) when is_map(s) and is_map(req), do: {:ok, Map.put(task, :rewind, nil)}

  defp reached("restore_files", point), do: {:ok, %{point | by: :driver}}
  defp reached(_intent, %{to: nil}), do: {:error, :rewind_unavailable}
  defp reached("continue", %{itself: false}), do: {:error, :rewind_copy_only}
  defp reached(_intent, point), do: {:ok, point}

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
