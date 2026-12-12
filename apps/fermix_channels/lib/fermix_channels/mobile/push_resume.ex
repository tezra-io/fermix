defmodule FermixChannels.Mobile.PushResume do
  @moduledoc """
  The start-up check of NOTIFY_ON_ACKNOWLEDGEMENT §3.4. A row's push task
  lives in memory, so an engine that stops between a row and its push, or
  inside the task's one wait, loses that push. When the phone channel's
  subtree starts, right after the push tasks' own supervisor and before any
  carrier takes a phone or `RequestCoordinator` runs a turn, this child looks
  once at each profile (`Timeline.profiles/2`, at most 64, a cut logged) and
  starts the usual push task
  (`Channels.Mobile.schedule_push/3`) for the newest row a push could be for,
  when it is above the push cursor and the read frontier and younger than a
  day (`Timeline.push_resume_row/2`). A row written while the phone channel
  was switched off is never among them: the cursor passed over it as it was
  written (`Channels.Mobile.push_row/3`), so switching the channel
  on pushes nothing for it.

  It starts nothing that lives: `start_link/1` runs the check in its caller
  and answers `:ignore`, so under the subtree's `rest_for_one` it runs again
  exactly when the push tasks' supervisor, or a child before it, started
  again, and never while the push tasks live.

  Only the newest row is looked at (N5): an older unread reply cut by the
  same stop gets no push of its own. A task that was cut is decided again as
  a whole, so a phone pushed before the stop may be pushed once more, which
  the app's record of what it announced hides. A row written in the moment
  between the push tasks' supervisor and this check starting may get two
  tasks: one extra push, accepted. The check runs only while phones are
  served (`:serving`), and a read that fails, or a store that cannot answer,
  is logged and starts nothing for its profile: the subtree starts all the
  same.
  """

  require Logger

  alias FermixChannels.Channels.Mobile
  alias FermixCore.Companion.Timeline

  # The most profiles the check looks at, more than any home has (one, main).
  @max_profiles 64

  @doc false
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  @doc """
  Run the check once, in the caller, and answer `:ignore`. `opts`:
  `:serving` (a function answering whether phones are served; none given:
  they are), `:store` and `:store_opts` (the timeline, `Timeline` by
  default), `:push_launcher` (where the tasks run; none given: the push
  tasks' own supervisor), and `:schedule_push` (a test's stand-in for
  `Channels.Mobile.schedule_push/3`).
  """
  @spec start_link(keyword()) :: :ignore
  def start_link(opts) when is_list(opts) do
    serving = Keyword.get(opts, :serving) || fn -> true end
    :ok = if serving.(), do: resume_profiles(opts), else: :ok
    :ignore
  end

  defp resume_profiles(opts) do
    store = Keyword.get(opts, :store, Timeline)

    case read(fn -> store.profiles(@max_profiles + 1, Keyword.get(opts, :store_opts, [])) end) do
      {:ok, profiles} when is_list(profiles) ->
        profiles |> within_bound() |> Enum.each(&resume_profile(&1, store, opts))

      other ->
        Logger.error("mobile push start-up check could not list the profiles: #{reason(other)}")
    end
  end

  # Bounded, and never cut in silence: the one past the bound says there are more.
  defp within_bound(profiles) when length(profiles) <= @max_profiles, do: profiles

  defp within_bound(profiles) do
    Logger.error(
      "mobile push start-up check found more than #{@max_profiles} profiles; " <>
        "the first #{@max_profiles} by name were looked at"
    )

    Enum.take(profiles, @max_profiles)
  end

  defp resume_profile(profile_id, store, opts) do
    case read(fn -> store.push_resume_row(profile_id, Keyword.get(opts, :store_opts, [])) end) do
      {:ok, nil} ->
        :ok

      {:ok, server_seq} when is_integer(server_seq) and server_seq > 0 ->
        start_push(profile_id, server_seq, store, opts)

      other ->
        Logger.error(
          "mobile push start-up check could not read the row to resume for " <>
            "#{profile_id}: #{reason(other)}"
        )
    end
  end

  defp start_push(profile_id, server_seq, store, opts) do
    Logger.info("mobile push start-up check resumes row #{server_seq} of #{profile_id}")
    schedule = Keyword.get(opts, :schedule_push, &Mobile.schedule_push/3)
    task_opts = [store: store, store_opts: Keyword.get(opts, :store_opts, [])]
    :ok = schedule.(profile_id, server_seq, task_opts ++ Keyword.take(opts, [:push_launcher]))
  end

  # A store that cannot answer, a Repo down or late, exits its caller: that
  # is a read that failed, logged, and the subtree starts all the same.
  defp read(answer) do
    answer.()
  catch
    :exit, reason -> {:error, {:store_exit, reason}}
  end

  defp reason({:error, reason}), do: inspect(reason)
  defp reason(other), do: inspect({:unexpected_answer, other})
end
