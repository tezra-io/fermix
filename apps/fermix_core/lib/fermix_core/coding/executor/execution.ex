defmodule FermixCore.Coding.Executor.Execution do
  @moduledoc """
  Launch authority for an interactive task. Resolve handles on the executing
  computer. The caller never supplies a command, path, identity or deadline.
  A receipt is durable before a temporary driver is started.
  """
  require Logger

  import FermixCore.Coding.Protocol, only: [is_run: 1, is_service: 1]

  alias FermixCore.Coding.Executor.Attachments
  alias FermixCore.Coding.Executor.Capacity
  alias FermixCore.Coding.Executor.ConfigReview
  alias FermixCore.Coding.Executor.ExtraFolders
  alias FermixCore.Coding.Executor.Folders
  alias FermixCore.Coding.Executor.Goal
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Executor.NativeEvidence
  alias FermixCore.Coding.Executor.OneShot
  alias FermixCore.Coding.Executor.Options
  alias FermixCore.Coding.Executor.Rewind
  alias FermixCore.Coding.Executor.Shown
  alias FermixCore.Coding.Executor.Spec
  alias FermixCore.Coding.Executor.Tail
  alias FermixCore.Coding.Executor.Title
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Store.Pages
  alias FermixCore.Coding.Store.Segments
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Harness.VendorConfig

  # How long a Send waits for a kept session to unload before it refuses.
  @unload_ms 30_000
  @untitled "New session"
  # What the turn of a run can say: the work, where it is done, and the model and the effort
  # for it. Every other field of a Send is its owner's alone.
  @of_a_run ~w(type coding_v request_id executor_id binding_revision expected_rev action_window
               intent agent folder_id task_id text model_id effort_id)

  @spec start(map(), map()) :: {:ok, map()} | {:error, term()}
  def start(scope, %{"type" => "coding_turn"} = req) when is_run(scope) do
    if req["intent"] in ~w(start continue) and Map.keys(req) -- @of_a_run == [],
      do: once(scope, req),
      else: {:error, :not_for_a_run}
  end

  def start(scope, %{"type" => "coding_turn"} = req) when is_map(scope), do: once(scope, req)

  @doc """
  Start session `task_id`'s next turn with a message another session sent it
  (`Executor.Delivery`), through the admission every Send passes. The turn's
  request is the message, so however often a message is tried, one turn starts
  with it. It names no choice: the session keeps its own (`Options.keep/2`).
  """
  @spec message(map(), %{message_id: String.t(), task_id: String.t(), text: String.t()}) ::
          {:ok, map()} | {:error, term()}
  def message(scope, %{message_id: id, task_id: task, text: text})
      when is_map(scope) and is_binary(id) and is_binary(task) and is_binary(text) do
    req = %{"type" => "session_message", "request_id" => id, "intent" => "continue"}
    once(scope, Map.merge(req, %{"task_id" => task, "text" => text}))
  end

  defp once(scope, req) do
    preparing(scope, req["request_id"], fn ->
      case receipt(scope, req["request_id"]) do
        {:ok, existing} -> duplicate(scope, existing, req)
        {:error, :not_found} -> admit(scope, req)
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  # A Send has no record until it is admitted, which can wait for a CLI or
  # for a kept session to unload: meanwhile this entry says it is under way.
  defp preparing(s, id, started) do
    {registry, key} = under_way(s, id)
    _ = Registry.register(registry, key, nil)

    try do
      started.()
    after
      Registry.unregister(registry, key)
    end
  end

  defp under_way(s, id),
    do:
      {Keyword.get(s.opts, :active, FermixCore.Coding.Active), {:preparing, s.home, s.actor, id}}

  defp duplicate(scope, record, req) do
    if digest(req) == record.digest,
      do: {:ok, published(scope, record)},
      else: {:error, :request_conflict}
  end

  # The text of a message names its sender as it is called now, which another
  # try may find changed: it stays the same message.
  defp digest(%{"type" => "session_message", "request_id" => id}),
    do: Protocol.digest(%{message: id})

  defp digest(req), do: Protocol.digest(req)

  defp admit(s, req, round \\ 1, before \\ nil) do
    with :ok <- at_work(s),
         {:ok, limit} <-
           Capacity.limit(Keyword.get_lazy(s.opts, :total_memory_bytes, &Capacity.total/0)),
         {:ok, task} <- target(s, req),
         {:ok, task} <- location(s, as_shown(task, before)),
         {:ok, task} <- Rewind.take(s, task, req),
         {:ok, task} <- Goal.take(s, task, req),
         {:ok, task} <- ExtraFolders.take(s, task, req),
         :ok <- ConfigReview.before_launch(s, task.root),
         :ok <- ExtraFolders.before_launch(s, task),
         {:ok, task} <- Spec.link(s, task, req),
         {:ok, program, host, login} <- prepare(s, task, req),
         :ok <- carried(program, req),
         {:ok, program} <- Goal.plan(program, task.agent, req),
         true <- s.authorized?.(),
         {:ok, attached} <- Attachments.take(s, req, task.agent) do
      program = heard(program, req)
      extra = %{attached: attached, host: host, login: login, displace: round == 1}
      claim = Map.merge(claim(s, req, task, program, limit), extra)
      program = readable(program, claim)
      loaded = current(s, task, Live.loaded(s, task))
      claim = Map.put(claim, :turn_before, before(s, req, task, loaded))
      retry(s, req, {round, task}, reserve(s, req, claim, program, loaded))
    else
      false -> {:error, :not_authorized}
      {:error, reason} -> {:error, reason}
    end
  end

  # Nothing is read or prepared for a run that is over or that nobody admitted. What one asked
  # for before is answered by its receipt (`once/2`), over or not.
  defp at_work(s) when is_run(s), do: OneShot.at_work(s)
  defp at_work(_s), do: :ok

  # A Send waits for at most one kept session to unload, then is admitted
  # once more from the start, displacing nothing. A hold the first round found
  # stale is free by then, so the second is told what the owner was shown.
  defp retry(s, req, {1, task}, {:unload, pid, refusal}),
    do: if(unloaded?(pid), do: admit(s, req, 2, task), else: {:error, refusal})

  defp retry(_s, _req, _round, {:unload, _pid, refusal}), do: {:error, refusal}
  defp retry(_s, _req, _round, result), do: result

  @doc "Whether a kept session's owner `pid` ended within `ms`, the wait a Send gives it unless named."
  @spec unloaded?(pid()) :: boolean()
  @spec unloaded?(pid(), pos_integer()) :: boolean()
  def unloaded?(pid, ms \\ @unload_ms) when is_pid(pid) and is_integer(ms) and ms > 0 do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> true
    after
      ms ->
        Process.demonitor(ref, [:flush])
        false
    end
  end

  # A new session is titled from its first prompt until the agent names it
  # or the owner renames it (`Coding.Store.Inventory`). A build takes its
  # specification's name instead (`Spec.link/3`).
  defp target(_s, %{"intent" => kind} = req) when kind in ["start", "build"] do
    {:ok,
     %{
       task_id: Protocol.id(),
       thread_id: Protocol.id(),
       agent: req["agent"],
       folder_id: req["folder_id"],
       project_id: req["project_id"],
       title: Title.from_prompt(req["text"]) || @untitled,
       native_id: nil
     }}
  end

  # Where another app has the session open, at work in it or at its prompt, no
  # turn goes in, the owner's or a message's: that app shows none of it and goes
  # on from its own conversation.
  #
  # A run goes on only in a session the store says is its own, which is asked before anything
  # is read of it. Nothing that session last ran with is the run's choice.
  defp target(%{run: run} = s, %{"intent" => "continue", "task_id" => id}) when is_run(s) do
    session = %{run_id: run.id, home: s.home, owner: s.owner, task_id: id}

    with {:ok, _its_own} <- one_shot(s, {:may_go_on, session}),
         {:ok, task} <- at_rest(s, id, :look),
         do: {:ok, Map.merge(task, %{model: nil, mode: nil, ultracode: nil, fast: nil})}
  end

  defp target(s, %{"intent" => "continue", "task_id" => id}), do: standing(s, id)

  # It goes on with its goal where a continue starts, and its owner says nothing more.
  defp target(s, %{"intent" => "resume_goal", "task_id" => id}) do
    with {:ok, task} <- standing(s, id) do
      if Harnesses.offers?(task.agent, "goal", task.abilities),
        do: {:ok, task},
        else: {:error, :unsupported_operation}
    end
  end

  # A session is shortened, or has its files given back, in a turn of its own, which starts
  # where a continue does. Only some harnesses can, and only some of those that shorten one
  # take words on what to keep.
  defp target(s, %{"intent" => intent, "task_id" => id} = req) when is_service(intent) do
    with {:ok, task} <- standing(s, id) do
      cond do
        not Harnesses.offers?(task.agent, intent, task.abilities) ->
          {:error, :unsupported_operation}

        is_map_key(req, "text") and not Harnesses.compact(task.agent).words ->
          {:error, :unknown_field}

        true ->
          {:ok, task}
      end
    end
  end

  # A fork is the first turn of a new session that starts from a copy of
  # the source's native history, which another app may still hold. Only some
  # harnesses can make one, and no other is offered it (`Store.Pages`).
  defp target(s, %{"intent" => "fork", "task_id" => id, "expected_rev" => rev}) do
    with {:ok, source} <- catalog(s, {:open, s, id}) do
      cond do
        not can_fork?(source) -> {:error, :unsupported_operation}
        source.revision != rev -> {:error, {:stale_revision, source.revision}}
        source.holder == "managed" -> {:error, :turn_active}
        is_nil(source.native_id) -> {:error, :missing_native_session}
        true -> {:ok, fork(source)}
      end
    end
  end

  defp target(_s, _), do: {:error, :unsupported_operation}

  @doc """
  Session `id` where it is at rest and no other app has it open, or why it is not. Its
  `shown_as` is the revision its owner saw, where this look at it moved that on.
  """
  @spec standing(map(), String.t()) :: {:ok, map()} | {:error, term()}
  def standing(s, id) when is_map(s) and is_binary(id), do: at_rest(s, id, :open)

  # `way` is how the session is opened (`opened/3`).
  defp at_rest(s, id, way) do
    with {:ok, task} <- opened(s, id, way),
         {:ok, task} <- anew(s, task, Pages.hold(task), way) do
      cond do
        word = Pages.hold(task) -> {:error, elsewhere(task, word)}
        task.holder == "managed" -> {:error, :turn_active}
        is_nil(task.native_id) -> {:error, :missing_native_session}
        true -> {:ok, task}
      end
    end
  end

  # The refusal says to fork only a session that can be copied.
  defp elsewhere(%{agent: agent} = task, word) when word in [:held_elsewhere, :hold_unknown],
    do: Protocol.held(word, agent, can_fork?(task))

  defp elsewhere(_task, word), do: word

  defp can_fork?(%{agent: agent, abilities: can}), do: Harnesses.offers?(agent, "fork", can)

  # The run whose session it is goes on there whether the folder is approved or not, so to it
  # both forms of the answer are the one session (`Store.Pages.look/4`).
  defp opened(s, id, :look) do
    case catalog(s, {:look, s, id}) do
      {:ok, {:unapproved, task}} -> {:ok, task}
      {:ok, %{} = task} -> {:ok, task}
      {:error, reason} -> {:error, reason}
    end
  end

  defp opened(s, id, :open), do: catalog(s, {:open, s, id})

  # The hold is as old as the harness's last answer, so one that would refuse this
  # turn is asked about once more, where the harness can be asked. No answer lifts one
  # that nothing can know to be over.
  defp anew(_s, task, word, _way) when word in [nil, :hold_unknown], do: {:ok, task}

  defp anew(s, task, _word, way) do
    case Shown.fresh(task.agent, [s], [store: s.store] ++ s.opts) do
      :ok -> freed(task, opened(s, task.task_id, way))
      :unasked -> {:ok, task}
      {:error, _reason} -> {:ok, task}
    end
  end

  # The request names the session as it was shown, before this look moved its
  # hold. Nothing else moved it where its revision is the next one.
  defp freed(%{revision: before}, {:ok, %{revision: now} = task}) when now == before + 1,
    do: {:ok, Map.put(task, :shown_as, before)}

  defp freed(_task, found), do: found

  defp as_shown(%{revision: now} = task, %{revision: now, shown_as: before}),
    do: Map.put(task, :shown_as, before)

  defp as_shown(task, _before), do: task

  @doc "The title of a session whose prompt had nothing to show, which stands in for a name."
  @spec untitled() :: String.t()
  def untitled, do: @untitled

  # A fork is built from its source's history, never from the spec its
  # source was built from.
  defp fork(source) do
    Map.merge(source, %{
      task_id: Protocol.id(),
      thread_id: Protocol.id(),
      native_id: nil,
      fork_of: source.native_id,
      source_task: source.task_id,
      source_revision: source.revision,
      spec_id: nil
    })
  end

  defp location(s, task) do
    id = task.folder_id

    with {:ok, folder} <- catalog(s, {:folder, s, id}),
         {:ok, %{folder_id: ^id} = confirmed} <- allowed(s, task, folder),
         :ok <- same_destination(task, confirmed, folder, s),
         {:ok, profile} <- catalog(s, {:profile, s, task.agent}),
         {:ok, fingerprint} <- VendorConfig.project(confirmed.root, folder.cwd) do
      task =
        if is_nil(task.native_id) and is_nil(task.project_id),
          do: Map.merge(task, %{project_id: confirmed.project_id, inferred: true}),
          else: task

      {:ok,
       Map.merge(task, %{
         root: confirmed.root,
         cwd: folder.cwd,
         profile: profile,
         folder_revision: folder.revision,
         vendor_config: fingerprint,
         entered: Protocol.digest(fingerprint)
       })}
    else
      {:ok, _} -> {:error, :folder_changed}
      {:error, reason} -> {:error, reason}
    end
  end

  # A run works in the folder it was admitted on, approved or not, and in no other. Everybody
  # else works in one that the owner approved.
  defp allowed(s, task, %{cwd: dir}) when is_run(s) do
    with {:ok, folder} <- Folders.folder(dir, s, s.opts),
         {:ok, :its_own} <- OneShot.may_work_in(s, task.agent, folder),
         do: {:ok, folder}
  end

  defp allowed(s, _task, %{approved: true, cwd: dir}), do: Folders.folder(dir, s, s.opts)
  defp allowed(_s, _task, _folder), do: {:error, :access_required}

  defp same_destination(%{root: root}, confirmed, _, _),
    do: if(root == confirmed.root, do: :ok, else: {:error, :folder_changed})

  defp same_destination(%{project_id: nil}, _, _, _), do: :ok

  defp same_destination(task, _, folder, s) do
    case s[:project_grant] do
      %{
        "project_id" => p,
        "executor_id" => e,
        "binding_revision" => b,
        "folder_id" => id,
        "folder_revision" => rev
      }
      when p == task.project_id and e == s.executor_id and b == s.binding_revision and
             id == folder.folder_id and rev == folder.revision ->
        :ok

      _ ->
        {:error, :wrong_project}
    end
  end

  defp prepare(s, task, req) do
    case Keyword.fetch(s.opts, :prepare) do
      {:ok, build} ->
        with {:ok, login, _} <- Options.account(s, task),
             {:ok, plan} <- build.(task, req, s.opts),
             do: {:ok, plan, nil, login[:account_id]}

      :error ->
        chosen(task, req, s)
    end
  end

  # The program hears nothing more of the owner's while it shortens a session or gives files
  # back.
  defp heard(program, %{"intent" => intent}) when is_service(intent),
    do: Map.put(program, :steer, false)

  defp heard(program, _req), do: program

  # A message that is part of its launch is words alone.
  defp carried(%{launch: %{message: :argument}}, %{"attach_ids" => _}),
    do: {:error, :attachments_unsupported}

  defp carried(_program, _req), do: :ok

  defp chosen(task, req, s) when is_run(s), do: Options.unattended(task, req, s)
  defp chosen(task, %{"type" => "session_message"}, s), do: Options.keep(task, s)
  defp chosen(task, req, s), do: Options.prepare(task, req, s)

  defp claim(s, req, task, program, limit) do
    Map.merge(task, %{
      home: s.home,
      owner: s.owner,
      actor: s.actor,
      roots: Enum.uniq([task.root | Enum.map(task.extras, & &1.cwd)]),
      holder: task.thread_id,
      generation: Protocol.id(),
      request_id: req["request_id"],
      action: req["intent"],
      digest: digest(req),
      message_id: if(req["type"] == "session_message", do: req["request_id"]),
      limit: limit,
      expected_rev: expected(req, task),
      turn_id: Protocol.id(),
      model: program[:model] || task[:model],
      permissions: program[:permissions],
      effort: program[:effort],
      ultracode: program[:ultracode],
      fast: program[:fast],
      fast_chosen: program[:fast_chosen],
      mode: program[:mode_id] || task[:mode]
    })
    |> Map.merge(Map.take(program, [:steer]))
    |> Map.merge(whose(s, task))
  end

  # The turn that is a run's work takes the run's own place, in its session as that now is.
  defp whose(%{run: run} = s, task) when is_run(s),
    do: %{source: :one_shot, run_id: run.id, expected_rev: task[:revision] || 0}

  defp whose(_s, _task), do: %{source: :code}

  # A message was written for the session as it now is, whatever its revision.
  defp expected(%{"type" => "session_message"}, task), do: task.revision
  defp expected(%{"intent" => "fork"}, _task), do: 0
  defp expected(%{"expected_rev" => rev}, %{shown_as: rev} = task), do: task.revision
  defp expected(req, _task), do: req["expected_rev"]

  defp reserve(s, req, c, program, loaded) do
    if reusable?(c, loaded),
      do: reuse(s, req, %{c | generation: loaded.generation}, program, loaded.pid),
      else: launch(s, req, c, program)
  end

  # A turn reads each file its message names by that file's own path, without
  # asking. Only a harness that is told so as it starts has arguments for that.
  # Where its program asks as the turn runs, its driver answers
  # (`Attachments.send/2`), and any other reads the copy as any file.
  defp rules(%{agent: agent, attached: attached}) do
    if Harnesses.can?(agent, :readable),
      do: Harnesses.fetch!(agent).readable(Attachments.named(attached)),
      else: []
  end

  defp readable(program, c) do
    case rules(c) do
      [] -> program
      flags -> Map.update!(program, :argv, &(&1 ++ flags))
    end
  end

  # A kept session answers from what its process holds in memory. Where the
  # harness lets another app run turns in it meanwhile, only a history whose
  # newest turn is still the session's own proves it has them all; any other
  # loads it afresh.
  defp current(_s, _task, nil), do: nil

  defp current(s, task, loaded) do
    if Harnesses.can?(task.agent, :claim), do: own(s, task, loaded), else: loaded
  end

  defp own(s, task, %{turn_ref: ref} = loaded) do
    case newest(s, task) do
      {:ok, ^ref} ->
        loaded

      _other ->
        Logger.info("Code loads a kept session afresh: its history does not end in its own turn")
        nil
    end
  end

  # A turn that gives the agent no message may have no name in the history, and a process that
  # is opened for one has had no other. So it is kept at the turn the history then ends in.
  defp before(s, %{"intent" => intent}, task, nil) when is_service(intent) do
    with true <- Harnesses.can?(task.agent, :claim),
         {:ok, ref} <- newest(s, task) do
      ref
    else
      _unread -> nil
    end
  end

  defp before(_s, _req, _task, _loaded), do: nil

  defp newest(s, task) do
    with {:ok, task} <- Options.resumable(s, task),
         {:ok, %{native_turn: id}} <- NativeEvidence.read(task, nil, Options.vendor_opts(s)),
         do: {:ok, Segments.reference(task.task_id, id)}
  end

  # A follow-up runs in a kept session only with what that session was
  # loaded with, under the account the CLI was signed in to then; any other
  # choice, folder or account, or a file its CLI must be let read, loads the
  # session afresh.
  @loaded_with [:permissions, :effort, :ultracode, :fast, :extra_folders, :fingerprint, :login]
  defp reusable?(_c, nil), do: false

  defp reusable?(c, loaded) do
    (c.action in ["continue", "resume_goal"] or is_service(c.action)) and
      not launched_back?(c) and
      not Goal.waits?(c) and
      rules(c) == [] and
      (is_nil(c.model) or c.model in loaded.models) and
      Enum.all?(@loaded_with, &(Map.fetch!(c, &1) == Map.fetch!(loaded, &1)))
  end

  # A program that is told where to go back to as it starts can't be told while it runs.
  defp launched_back?(%{rewind: %{by: :launch}}), do: true
  defp launched_back?(_c), do: false

  defp reuse(s, req, c, program, pid) do
    case Live.admit(pid, s, c, req, program) do
      {:ok, receipt} ->
        {:ok, taken(s, c, receipt)}

      {:error, :busy} ->
        discard(c, existing(s, req))

      {:error, why} when why in [:unloading, :holder_busy] ->
        discard(c, {:unload, pid, :turn_active})

      refused ->
        discard(c, refused)
    end
  catch
    :exit, {why, {GenServer, :call, _}} when why in [:noproc, :normal] ->
      discard(c, {:unload, pid, :turn_active})

    :exit, {_, {GenServer, :call, _}} ->
      discard(c, {:error, :outcome_unknown})
  end

  defp launch(s, req, c, program) do
    sup = Keyword.get(s.opts, :sessions, FermixCore.Coding.Sessions)

    case DynamicSupervisor.start_child(sup, {Live, {s, c.task_id, self()}}) do
      {:ok, pid} ->
        case Live.admit(pid, s, c, req, program) do
          {:ok, receipt} -> {:ok, taken(s, c, receipt)}
          # The store marked one kept session releasing, still counted, and
          # asked its owner to unload it: the Send waits for that owner.
          {:error, {:displace, owner}} -> discard(c, {:unload, owner, :code_capacity_full})
          refused -> discard(c, refused)
        end

      {:error, {:already_started, pid}} ->
        discard(c, occupied(s, req, c, pid))

      {:error, _reason} ->
        discard(c, {:error, :driver_unavailable})
    end
  catch
    :exit, {_, {GenServer, :call, _}} -> discard(c, {:error, :outcome_unknown})
  end

  # An app that follows the session can hold what this turn takes back from it.
  defp taken(s, %{action: "continue", rewind: %{}, task_id: id}, receipt) do
    :ok = Tail.taken_back(s, id)
    published(s, receipt)
  end

  defp taken(s, _c, receipt), do: published(s, receipt)

  # The task's owner runs a turn, or keeps the session loaded with other
  # choices and must unload it first.
  defp occupied(s, req, c, pid) do
    if Live.active?(s, c.task_id) do
      existing(s, req)
    else
      send(pid, :release)
      {:unload, pid, :turn_active}
    end
  end

  # Copies no turn took. A started turn removes its own when it ends.
  defp discard(c, result) do
    :ok = Attachments.release(c.attached)
    result
  end

  defp existing(s, req) do
    case receipt(s, req["request_id"]) do
      {:ok, r} -> duplicate(s, r, req)
      {:error, :not_found} -> {:error, :turn_active}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  What became of the Send `id`. One with no record that is not being
  prepared is made void before it is `:never_started`, so that stays true
  whatever still arrives.
  """
  @spec status(map(), String.t()) :: {:ok, map()} | {:error, term()}
  def status(scope, id) when is_binary(id) do
    case receipt(scope, id) do
      {:ok, r} -> reported(scope, r)
      {:error, :not_found} -> unrecorded(scope, id)
      {:error, reason} -> {:error, reason}
    end
  end

  defp unrecorded(scope, id) do
    {registry, key} = under_way(scope, id)

    with [] <- Registry.lookup(registry, key),
         {:ok, r} <- operation(scope, {:void, scope.home, scope.actor, id}) do
      # It was admitted between the two looks.
      reported(scope, r)
    else
      [_ | _] -> {:error, :outcome_unknown}
      {:error, reason} -> {:error, reason}
    end
  end

  defp reported(scope, r) do
    with {:ok, status} <- operation(scope, {:state, r}),
         do: {:ok, Map.put(published(scope, r), :status, Protocol.outcome(status))}
  end

  defp published(s, r) do
    r
    |> Map.take([:task_id, :thread_id, :turn_id, :revision, :project_id])
    |> Map.put(:executor_id, s.executor_id)
  end

  defp receipt(s, id), do: operation(s, {:receipt, s.home, s.actor, id})
  defp operation(s, op), do: MachineStore.operation({:turn, op}, server: s.store)
  defp catalog(s, op), do: MachineStore.operation({:catalog, op}, server: s.store)

  defp one_shot(s, op),
    do: MachineStore.operation({:one_shot, s.executor_id, op}, server: s.store)
end
