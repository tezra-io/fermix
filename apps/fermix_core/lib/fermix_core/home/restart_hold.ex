defmodule FermixCore.Home.RestartHold do
  @moduledoc """
  What holds an Always On server's restart after an update (M97 §3.4): a
  move under way, as before, and what is in progress, for at most #{10}
  minutes in all from the oldest one's start: work on a computer (a command,
  a screen session or a message send it runs for the home) and a backup being
  made, from its capture until its last target is stored or failed.
  `home.status` answers it as `restart_hold`, and the server's update
  (`fermix-update`) restarts the engine only once it is null or its `wait_s`
  is 0: work still running then ends as a receipt or unknown (§6.3), a backup
  still being made ends unfinished, and neither holds the server back for
  longer. A local coding operation keeps a separate hold until it finishes.

  Pure: `view/3` takes the move's phase (one the move code treats as
  pending, or nil), what is in progress (each a map with its `started_at`, a
  backup's with `kind: :backup`), and the time now. A restart the owner asks
  for is not one after an update: `home.restart` hands in no backup.
  """

  @max_wait_s 600
  # The phases the move code treats as pending: this server sending its home,
  # or a candidate enrolling or receiving one (`packaging/cloud/first-boot.sh`
  # reads the same list).
  @move_phases ~w(requested streaming committing aborting enrolling receiving staged activating)

  @type hold :: %{
          reason: :move | :computer_work | :backup | :coding_work,
          count: non_neg_integer(),
          wait_s: 0..600,
          sentence: String.t()
        }

  @typedoc "One thing in progress: work on a computer, or a backup by its `kind`."
  @type running :: %{
          required(:started_at) => DateTime.t(),
          optional(:kind) => :backup,
          optional(atom()) => term()
        }

  @doc "The longest what is in progress holds a restart, in seconds."
  @spec max_wait_s() :: pos_integer()
  def max_wait_s, do: @max_wait_s

  @doc """
  The hold on a restart, or nil: a pending move holds it for as long as it
  runs (`wait_s` #{600}, read again at each update); what is in progress
  holds it until #{600} seconds after the oldest started, then `wait_s` is 0.
  """
  @spec view(String.t() | nil, [running()], DateTime.t()) :: hold() | nil
  def view(phase, running, %DateTime{} = now), do: view(phase, running, now, 0)

  @doc "For local coding work the interval schedules a recheck. No elapsed time ends the hold."
  @spec view(String.t() | nil, [running()], DateTime.t(), non_neg_integer() | :unknown) ::
          hold() | nil
  def view(phase, running, %DateTime{} = now, n)
      when (is_nil(phase) or is_binary(phase)) and is_list(running) and
             (n == :unknown or (is_integer(n) and n >= 0)) do
    if phase in @move_phases, do: move_hold(), else: operations(n, running, now)
  end

  defp operations(:unknown, _running, _now),
    do: %{reason: :coding_work, count: 0, wait_s: @max_wait_s, sentence: unknown_sentence()}

  defp operations(0, [], _now), do: nil
  defp operations(0, running, now), do: work_hold(running, now)

  defp operations(n, _running, _now),
    do: %{reason: :coding_work, count: n, wait_s: @max_wait_s, sentence: coding_sentence()}

  @doc "The hold as `home.status` answers it, or nil."
  @spec to_map(hold() | nil) :: map() | nil
  def to_map(nil), do: nil

  # The released management schema has a closed enum, and an app that meets a
  # reason it does not know reads no status at all. The updater reads only
  # `wait_s`, again at each run, before it restarts.
  def to_map(%{reason: reason} = hold) when reason in [:backup, :coding_work],
    do: to_map(%{hold | reason: :computer_work})

  def to_map(%{reason: reason, count: count, wait_s: wait_s, sentence: sentence}),
    do: %{
      "reason" => Atom.to_string(reason),
      "count" => count,
      "wait_s" => wait_s,
      "sentence" => sentence
    }

  @doc "Every sentence a hold says, for the copy rules."
  @spec sentences() :: [String.t()]
  def sentences,
    do: [
      unknown_sentence(),
      coding_sentence(),
      move_sentence(),
      work_sentence(1),
      work_sentence(3),
      backup_sentence(),
      backup_and_work_sentence()
    ]

  defp move_hold,
    do: %{reason: :move, count: 0, wait_s: @max_wait_s, sentence: move_sentence()}

  defp work_hold(running, now) do
    oldest = running |> Enum.map(&started_at!/1) |> Enum.min(DateTime)
    waited = max(DateTime.diff(now, oldest, :second), 0)
    {reason, sentence} = running |> Enum.split_with(&backup?/1) |> said()

    %{
      reason: reason,
      count: length(running),
      wait_s: max(@max_wait_s - waited, 0),
      sentence: sentence
    }
  end

  defp said({[], work}), do: {:computer_work, work_sentence(length(work))}
  defp said({_backup, []}), do: {:backup, backup_sentence()}
  defp said({_backup, _work}), do: {:computer_work, backup_and_work_sentence()}

  defp backup?(running), do: Map.get(running, :kind) == :backup

  defp started_at!(%{started_at: %DateTime{} = at}), do: at

  defp started_at!(other),
    do: raise(ArgumentError, "work in progress needs its started_at: #{inspect(other)}")

  defp unknown_sentence, do: "Coding status is unavailable. Check the computer before restarting."

  defp coding_sentence,
    do:
      "Coding is in progress on this computer. Wait for it to finish or stop the work before restarting."

  defp move_sentence,
    do: "A move is under way, so Fermix on your server restarts once it is done."

  defp work_sentence(1),
    do:
      "Fermix on your server restarts once the work it runs on a computer ends, or in " <>
        "ten minutes at most."

  defp work_sentence(_count),
    do:
      "Fermix on your server restarts once the work it runs on your computers ends, or in " <>
        "ten minutes at most."

  # An app shows the hold whenever there is one, with or without an update to
  # come, and backups run every few hours: these say what a restart after an
  # update does, never that one is coming.
  defp backup_sentence,
    do:
      "Fermix on your server is making a backup. A restart after an update waits until it is " <>
        "stored, ten minutes at most."

  defp backup_and_work_sentence,
    do:
      "Fermix on your server is making a backup and running work on a computer. A restart " <>
        "after an update waits until both are done, ten minutes at most."
end
