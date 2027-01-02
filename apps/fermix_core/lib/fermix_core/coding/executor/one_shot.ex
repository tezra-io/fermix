defmodule FermixCore.Coding.Executor.OneShot do
  @moduledoc """
  The executor's half of the home's own run, which a chat or a job started: its work, done as
  a turn of a session on this computer. What the run asks (`Coding.Executor.run/2`) becomes
  requests of the contract here, since only this computer knows what they have to name: the ID
  of a folder, a harness's models, and the run's own row. An app was given all three in a
  listing. Here is said too whether the run is at work still, and how it ends with its turn.

  The records, and whose session is whose, are `Coding.Store.OneShot`.
  """
  require Logger

  import FermixCore.Coding.Protocol, only: [is_run: 1]

  alias FermixCore.Coding.Executor
  alias FermixCore.Coding.Executor.ConfigReview
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Options
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.OneShot, as: Records
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig

  # How often a stop is asked for while the revision of its session moves on.
  @stops 5
  # What ends a turn because somebody wanted that.
  @wanted ~w(owner_stop access_revoked)

  @doc """
  Do what the run of scope `s` asks. It is authorized for as long as it is at work, so one that
  was cancelled while its start was prepared starts nothing.
  """
  @spec ask(map(), Executor.asked()) :: {:ok, map()} | {:error, term()}
  def ask(s, asked) when is_run(s),
    do: asked(Map.put(s, :authorized?, fn -> at_work(s) == :ok end), asked)

  defp asked(s, {:start, %{agent: agent, folder: folder} = work}) when is_binary(folder) do
    with {:ok, %{folder_id: id} = found} <- Folders.folder(folder, s, s.opts),
         place = %{"agent" => agent, "folder_id" => id, "expected_rev" => 0},
         {:ok, request} <- turn(s, work, Map.put(place, "intent", "start")),
         :ok <- listed(s, agent, found),
         do: Executor.call(s, request)
  end

  # A run was shown no revision. It goes on in the session as that is now (`Execution`).
  defp asked(s, {:go_on, %{task_id: task} = work}) do
    fields = %{"intent" => "continue", "task_id" => task, "expected_rev" => 1}
    with {:ok, request} <- turn(s, work, fields), do: Executor.call(s, request)
  end

  defp asked(s, :stop) do
    case row(s) do
      {:ok, %{turn_id: turn} = row} when is_binary(turn) -> stop(s, row, 1, @stops)
      {:ok, _no_turn} -> {:error, :wrong_turn}
      {:error, reason} -> {:error, reason}
    end
  end

  defp asked(s, :status) do
    turn = Records.turn_request(s.run.id)
    request(s, "coding_status", %{"original_request_id" => turn})
  end

  # Code lists the run's own folder from now on, as the folders' page lists one, which approves
  # nothing. None is listed for a run that starts nothing now: its request is refused for that,
  # or answered by its receipt (`Execution`).
  defp listed(s, agent, folder) do
    with :ok <- at_work(s),
         {:ok, :its_own} <- may_work_in(s, agent, folder),
         operation = {:catalog, {:folders, s, [folder]}},
         {:ok, _listed} <- MachineStore.operation(operation, server: s.store) do
      :ok
    else
      {:error, why} when why in [:disabled, :not_authorized, :run_has_turn] -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # One request ID for the one turn a run has, and nothing that is another the next time.
  defp turn(s, work, fields) do
    fields
    |> Map.merge(Options.named(work[:model], work[:effort]))
    |> Map.merge(%{"text" => work.text, "request_id" => Records.turn_request(s.run.id)})
    |> Map.put("action_window", s.run.id)
    |> then(&valid(s, "coding_turn", &1))
  end

  # The store names the revision there is to a stop that came with another.
  defp stop(_s, _row, rev, 0), do: {:error, {:stale_revision, rev}}

  defp stop(s, row, rev, left) do
    asked = %{"task_id" => row.task_id, "turn_id" => row.turn_id, "expected_rev" => rev}

    case request(s, "coding_cancel", Map.put(asked, "action_window", row.run_id)) do
      {:error, {:stale_revision, now}} -> stop(s, row, now, left - 1)
      answer -> answer
    end
  end

  defp request(s, type, fields),
    do: with({:ok, request} <- valid(s, type, fields), do: Executor.call(s, request))

  # As at every door of Code, the contract comes first.
  defp valid(s, type, fields) do
    envelope = %{
      "type" => type,
      "coding_v" => Protocol.version(),
      "request_id" => Protocol.id(),
      "executor_id" => s.executor_id,
      "binding_revision" => s.binding_revision
    }

    request = Map.merge(envelope, fields)
    with :ok <- Protocol.validate(request), do: {:ok, request}
  end

  @doc """
  Whether the run of scope `s` is at work, by its row in this computer's store, which admitted
  it: one that is over, or that nobody admitted, may start nothing. Nor may any while Code is
  off.
  """
  @spec at_work(map()) :: :ok | {:error, term()}
  def at_work(s) when is_run(s) do
    with true <- Protocol.available?(s.opts),
         {:ok, %{status: word}} when word in ~w(starting running) <- row(s) do
      :ok
    else
      false -> {:error, :disabled}
      {:ok, _over} -> {:error, :not_authorized}
      {:error, :not_found} -> {:error, :not_authorized}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Whether `folder` (`Folders.folder/3`) is the one that the run of scope `s` was admitted on for
  the harness `agent`, by its row, as the begin of its turn asks once more.
  """
  @spec may_work_in(map(), String.t(), map()) :: {:ok, :its_own} | {:error, term()}
  def may_work_in(s, agent, %{root: root, cwd: cwd}) when is_run(s) and is_binary(agent) do
    place = %{run_id: s.run.id, actor: s.actor, agent: agent, roots: [root], cwd: cwd}
    MachineStore.operation({:one_shot, s.executor_id, {:may_work_in, place}}, server: s.store)
  end

  @doc "Whether `turn` is the work of the run of scope `s`, which may stop that one alone."
  @spec own_turn(map(), String.t()) :: :ok | {:error, term()}
  def own_turn(s, turn) when is_run(s) and is_binary(turn) do
    case row(s) do
      {:ok, %{turn_id: ^turn}} -> :ok
      {:ok, _another} -> {:error, :wrong_turn}
      {:error, :not_found} -> {:error, :wrong_turn}
      {:error, reason} -> {:error, reason}
    end
  end

  defp row(s),
    do: MachineStore.operation({:one_shot, s.executor_id, {:read, s.run.id}}, server: s.store)

  @doc """
  How the run of scope `s` ends, whose turn of claim `c` ended with `outcome` for `reason`, for
  the store that ends both at once (`Store.OneShot.end_run/3`): in the words a run ends with,
  the turn's own failure beside them, and with what changed of the startup files the run
  watches since it was admitted, which waits for the owner as after any run. It has no report
  yet.
  """
  @spec ended(map(), map(), String.t(), String.t() | nil) :: map()
  def ended(s, c, outcome, reason) when is_run(s) and is_map(c) and is_binary(outcome) do
    %{
      status: status(outcome, reason),
      outcome: Protocol.failure(reason),
      changes: changes(s, c),
      report: %{}
    }
  end

  defp status(outcome, _reason) when outcome in ~w(completed failed), do: outcome
  defp status("interrupted", reason) when reason in @wanted, do: "cancelled"
  defp status(outcome, _reason) when outcome in ~w(interrupted unknown), do: "interrupted"

  # What the owner took in the folder meanwhile is no change of the run's. Where the store
  # cannot say, all that differs is one, and asks them once more, as at the end of any run.
  defp changes(%{run: %{id: id}} = s, c) do
    case ConfigReview.held(s.store, id) do
      {:ok, held} ->
        changed(held)

      {:error, reason} ->
        Logger.warning(
          "harness run #{id}: its settings check could not be read (#{inspect(reason)}); " <>
            "its startup files are compared with those its turn started on"
        )

        changed(c.vendor_config)
    end
  end

  defp changed(before) do
    changes = VendorConfig.changes(before)
    if changes != %{}, do: changes
  end
end
