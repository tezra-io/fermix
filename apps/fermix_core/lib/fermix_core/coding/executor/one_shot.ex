defmodule FermixCore.Coding.Executor.OneShot do
  @moduledoc """
  The executor's half of the home's own run, which a chat or a job started: its work, done as
  a turn of a session on this computer. What the run asks (`Coding.Executor.run/2`) becomes
  requests of the contract here, since only this computer knows what they have to name: the ID
  of a folder, a harness's models, and the run's own row. An app was given all three in a
  listing. Here is said too whether the run is at work still, how long its turn may take
  (`clock/1`), and how it ends with that (`ended/4`). What its harness asks, the run may read and
  pass the owner's answer on to (`own_answer/2`).

  The records, and whose session is whose, are `Coding.Store.OneShot`.
  """
  require Logger

  import FermixCore.Coding.Protocol, only: [is_run: 1]

  alias FermixCore.Coding.Executor
  alias FermixCore.Coding.Executor.ConfigReview
  alias FermixCore.Coding.Executor.Decision
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Executor.Options
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.OneShot, as: Records
  alias FermixCore.Coding.Usage
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.Run
  alias FermixCore.Harness.VendorConfig
  alias FermixCore.Text
  alias FermixCore.Timeouts

  # How often a stop or an answer is asked for while the revision of its session moves on.
  @asks 5
  # What an answer to a request can say beside its choice.
  @more_said ~w(answers reason confirmation_id)
  # What ends a turn because somebody wanted that.
  @wanted ~w(owner_stop access_revoked)
  # The most bytes each part of a report takes as JSON. Together they are under what the store
  # takes of one (`Store.OneShot`), so no turn fails to be recorded for what it reports.
  @reply_json 100_000
  @words_json 3_072
  @name_json 1_600
  @usage_json 512
  @limits_json 16_384
  # The refused steps, of which one alone always fits, and how many are held until then.
  @steps_json 6_144
  @steps 32
  # The longest time limit, in milliseconds: 49 days, which any timer takes (`clock/1`).
  @longest_ms 4_294_967_295

  @typedoc """
  What a run's turn knows as it ends: why it did, its harness's last reply, that one's words for
  a failure and its own ID of the session, the model the turn was seen to run on, the tokens it
  used, the steps that were refused in it, and what the plan said where it was asked (`Live`).
  """
  @type known :: %{
          reason: String.t() | nil,
          reply: String.t() | nil,
          words: String.t() | nil,
          native_id: String.t() | nil,
          model: String.t() | nil,
          usage: map() | nil,
          refused: refused(),
          plan: {:used_up, [Usage.limit()]} | :not_used_up | :no_answer | nil
        }

  @typedoc "How many steps of a run's turn were refused by whom, and the last of them, newest first."
  @type refused :: %{
          nobody: non_neg_integer(),
          owner: non_neg_integer(),
          steps: [%{title: String.t(), detail: String.t(), by: :nobody | :owner}]
        }

  @doc """
  Do what the run of scope `s` asks. It is authorized for as long as it is at work, so one that
  was cancelled while its start was prepared starts nothing. Nothing is prepared for work that
  comes without the time it may take, or with more than any run has.
  """
  @spec ask(map(), Executor.asked()) :: {:ok, map() | [Decision.request()]} | {:error, term()}
  def ask(s, asked) when is_run(s) do
    with {:ok, s} <- limited(s, asked),
         do: asked(Map.put(s, :authorized?, fn -> at_work(s) == :ok end), asked)
  end

  # No request of the contract says how long a turn may take, so the scope does.
  defp limited(s, {op, %{limit_ms: ms}})
       when op in [:start, :go_on] and is_integer(ms) and ms in 1..@longest_ms,
       do: {:ok, %{s | run: Map.put(s.run, :limit_ms, ms)}}

  defp limited(_s, {op, _work}) when op in [:start, :go_on], do: {:error, :invalid_field}
  defp limited(s, _of_its_turn), do: {:ok, s}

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

  defp asked(s, :stop),
    do: with({:ok, turn} <- its_turn(s), do: at_revision(s, "coding_cancel", turn, 1, @asks))

  defp asked(s, :requests),
    do: with({:ok, turn} <- its_turn(s), do: Live.requests(s, turn["task_id"], turn["turn_id"]))

  defp asked(s, {:answer, %{decision_id: id, digest: digest, answer: answer}})
       when is_binary(id) and is_binary(digest) and answer in [:allow_once, :deny] do
    with :ok <- attended(s),
         {:ok, turn} <- its_turn(s),
         {:ok, %{digest: ^digest, choices: [yes, no]}} <- waits(s, turn, id) do
      choice = if answer == :allow_once, do: yes, else: no
      given = %{"decision_id" => id, "digest" => digest, "choice_id" => choice.id}
      at_revision(s, "coding_answer", Map.merge(turn, given), 1, @asks)
    else
      {:ok, %{digest: ^digest, choices: []}} -> {:error, :not_for_a_run}
      {:ok, _changed} -> {:error, :changed_action}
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

  defp its_turn(s) do
    case row(s) do
      {:ok, %{turn_id: turn, task_id: task}} when is_binary(turn) ->
        {:ok, %{"task_id" => task, "turn_id" => turn}}

      {:ok, _no_turn} ->
        {:error, :wrong_turn}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The store names the revision there is to what came with another.
  defp at_revision(_s, _type, _asked, rev, 0), do: {:error, {:stale_revision, rev}}

  defp at_revision(s, type, asked, rev, left) do
    fields = Map.merge(asked, %{"expected_rev" => rev, "action_window" => s.run.id})

    case request(s, type, fields) do
      {:error, {:stale_revision, now}} -> at_revision(s, type, asked, now, left - 1)
      answer -> answer
    end
  end

  # One that waits no more was answered, by whoever that was, or its harness took it back.
  defp waits(s, %{"task_id" => task, "turn_id" => turn}, id) do
    with {:ok, waiting} <- Live.requests(s, task, turn) do
      case Enum.find(waiting, &(&1.decision_id == id)) do
        nil -> {:error, :already_resolved}
        request -> {:ok, request}
      end
    end
  end

  defp attended(s), do: if(attended?(s), do: :ok, else: {:error, :not_for_a_run})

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

  @doc """
  Whether the answer `request` (`coding_answer`) is one that the run of scope `s` may pass on for
  its owner: to what waits in its own turn, with one of the two choices it has for a run
  (`Decision.request/1`) and no word beside it. A run that no chat started has nobody's.
  """
  @spec own_answer(map(), map()) :: :ok | {:error, term()}
  def own_answer(s, %{"turn_id" => turn, "decision_id" => id} = request) when is_run(s) do
    with :ok <- attended(s),
         :ok <- own_turn(s, turn),
         {:ok, %{choices: choices}} <- waits(s, request, id) do
      theirs? = request["choice_id"] in Enum.map(choices, & &1.id)
      if theirs? and plain?(request), do: :ok, else: {:error, :not_for_a_run}
    end
  end

  defp plain?(request), do: not Enum.any?(@more_said, &is_map_key(request, &1))

  defp row(s),
    do: MachineStore.operation({:one_shot, s.executor_id, {:read, s.run.id}}, server: s.store)

  @doc """
  The clock of a turn of scope `s`, which the turn's process starts as it has the turn, and which
  tells it `{:timeout, clock, :time_over}`. A run's turn has the time its run has, whatever it
  waits for meanwhile. Any other has no limit, and no clock.
  """
  @spec clock(map()) :: reference() | nil
  def clock(s) when is_run(s), do: :erlang.start_timer(s.run.limit_ms, self(), :time_over)
  def clock(s) when is_map(s), do: nil

  @doc """
  Whether what the turn of scope `s` asks can wait for an answer. A run that no chat started has
  nobody to give one (`Store.OneShot.attended?/1`).
  """
  @spec attended?(map()) :: boolean()
  def attended?(s) when is_run(s), do: Records.attended?(s.run.lineage)
  def attended?(s) when is_map(s), do: true

  @doc "No step of a turn was refused yet."
  @spec none_refused() :: refused()
  def none_refused, do: %{nobody: 0, owner: 0, steps: []}

  @doc "What was refused in a turn, and now what `card` asked too, `by` whom it was."
  @spec refused(refused(), map(), :nobody | :owner) :: refused()
  def refused(%{steps: steps} = refused, %{step: step}, by) when by in [:nobody, :owner] do
    steps = Enum.take([Map.put(step, :by, by) | steps], @steps)
    %{refused | steps: steps} |> Map.update!(by, &(&1 + 1))
  end

  @doc """
  Whether `said` is what a report has of the steps that were refused (`refused/3`), read back
  from JSON: no more of them than a turn holds, in no more room than a report has for them.
  """
  @spec refused?(term()) :: boolean()
  def refused?(%{"nobody" => nobody, "owner" => owner, "steps" => [_ | _] = steps})
      when is_integer(nobody) and nobody >= 0 and is_integer(owner) and owner >= 0 do
    length(steps) <= min(nobody + owner, @steps) and Enum.all?(steps, &step?/1) and
      json_bytes(steps) <= @steps_json
  end

  def refused?(_other), do: false

  defp step?(%{"title" => title, "detail" => detail, "by" => by}),
    do: is_binary(title) and is_binary(detail) and by in ~w(nobody owner)

  defp step?(_other), do: false

  @doc "The time of the run of scope `s` is over, in the trace of its turn, as any run's is."
  @spec expired(map(), map()) :: :ok
  def expired(s, %{id: id}) when is_run(s) and is_binary(id) do
    at = %{session_id: "harness_" <> id}
    {:error, _over} = Timeouts.expired(:harness_wall_clock, s.run.limit_ms, at)
    :ok
  end

  @doc """
  How the run of scope `s` ends, whose turn of claim `c` ended with `outcome`, for the store that
  ends both at once (`Store.OneShot.end_run/3`): in the words a run ends with, the turn's own
  failure beside them, with what changed of the startup files the run watches since it was
  admitted, which waits for the owner as after any run, and with what it reports.

  The report is for the chat or the job the run is from. What it says came from outside, so it is
  kept and handed on, and no code reads a sentence of it.
  """
  @spec ended(map(), map(), String.t(), known()) :: map()
  def ended(s, c, outcome, %{reason: _} = known)
      when is_run(s) and is_map(c) and is_binary(outcome) do
    {outcome, reason, reply} = answered(outcome, known)
    status = status(outcome, reason)
    told = %{reply: reply, limit_minutes: minutes(s, outcome, reason)}

    %{
      status: status,
      outcome: Protocol.failure(reason),
      changes: changes(s, c),
      report: report(status, told, known)
    }
  end

  # A run was asked for an answer. Its program may say that it is done and have given none. What
  # it said in a turn that failed, or that was stopped, is none either.
  defp answered("completed", known) do
    case last_reply(known.reply) do
      nil -> {"failed", "incomplete_result", nil}
      reply -> {"completed", known.reason, reply}
    end
  end

  # Its harness ended the turn at a no, and says of that that it was stopped, which nobody asked.
  defp answered("interrupted", %{reason: nil, refused: %{steps: [_ | _]}}),
    do: {"failed", "incomplete_result", nil}

  defp answered(outcome, known), do: {outcome, known.reason, nil}

  # Cut where the result text of any run is.
  defp last_reply(nil), do: nil

  defp last_reply(text) do
    text = Text.truncate_utf8(text, Run.result_text_max())
    if String.trim(text) != "", do: within(text, @reply_json)
  end

  defp status(outcome, _reason) when outcome in ~w(completed failed), do: outcome
  defp status("interrupted", reason) when reason in ~w(timeout pending_decision), do: "failed"
  defp status("interrupted", reason) when reason in @wanted, do: "cancelled"
  defp status(outcome, _reason) when outcome in ~w(interrupted unknown), do: "interrupted"

  defp minutes(s, "interrupted", "timeout"), do: div(s.run.limit_ms, 60_000)
  defp minutes(_s, _outcome, _reason), do: nil

  # Nobody knows what a turn that got lost has done.
  defp report("interrupted", _told, _known), do: %{}

  defp report(_status, told, known) do
    %{
      words: within(known.words, @words_json),
      native_id: within(known.native_id, @name_json),
      model: within(known.model, @name_json),
      usage: if(json_bytes(known.usage) <= @usage_json, do: known.usage),
      refused: steps(known.refused)
    }
    |> Map.merge(told)
    |> Map.merge(plan(known.plan))
    |> Map.reject(fn {_part, value} -> is_nil(value) end)
  end

  # The last ones there is room for, in the order they were asked.
  defp steps(%{steps: []}), do: nil

  defp steps(%{steps: steps} = refused),
    do: %{refused | steps: steps |> fitting(@steps_json) |> Enum.reverse()}

  defp plan({:used_up, limits}), do: %{limits: limits |> Usage.lines() |> fitting(@limits_json)}
  defp plan(:no_answer), do: %{plan_unread: true}
  defp plan(said) when said in [nil, :not_used_up], do: %{}

  # As many of them as there is room for.
  defp fitting(lines, room) do
    {lines, _left} =
      Enum.flat_map_reduce(lines, room, fn line, left ->
        left = left - json_bytes(line) - 2
        if left >= 0, do: {[line], left}, else: {:halt, left}
      end)

    lines
  end

  # JSON writes a byte of a text as six at most.
  defp within(nil, _bytes), do: nil

  defp within(text, bytes) do
    if json_bytes(text) <= bytes, do: text, else: Text.truncate_utf8(text, div(bytes - 2, 6))
  end

  defp json_bytes(value), do: value |> Jason.encode!() |> byte_size()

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
