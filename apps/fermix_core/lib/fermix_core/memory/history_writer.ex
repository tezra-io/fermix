defmodule FermixCore.Memory.HistoryWriter do
  @moduledoc """
  The durable half of `FermixCore.Memory.ConversationStore`: per conversation,
  the queue of durable steps the store's calls made, each run in a task of its
  own, one at a time and in the order the store sent them. A step is an
  insert, a clear's delete or a replace with its checkpoint, each with its
  bounded retry, or a load, whose rows go back to the store that asked
  (`{:history_loaded, key, result}`). A load queued behind a conversation's
  earlier steps reads what they left, so a store's first read of a
  conversation comes after every write an earlier store queued for it. A
  write whose attempts are spent, or whose task ended without answering, is
  reported to the store that queued it (`{:history_write_failed, key,
  operation}`), which forgets the conversation; the steps queued behind it
  still run.

  It starts before `Memory.Repo` and the store, and outlives both: a store
  that dies leaves its steps here to land, and so does a Repo that dies. A
  Repo that is not running is no refused write: a step that finds none waits
  for it, in its task, and runs once it is back, having spent no attempt. It
  waits as long as its store was told the tree may take to start the Repo
  again (`Timeouts.repo_return/0` in the application), and a Repo still away
  then has failed the step for good. All that touches the Repo runs in a
  step's task; this process never calls the Repo, never waits on anything,
  and never raises on what it is sent, a call it does not take included.

  Its tasks run under a task supervisor of its own, beside it under one
  supervisor (`start_link/1`) that ends both when either ends and passes
  that up, so no task outlives the writer that started it. A writer that
  dies loses the steps it held, and under the application's `:rest_for_one`
  tree the Repo and the store restart after it, the store with nothing in
  memory: what was queued is lost with the cache that held it, and memory
  and the database agree again.
  """

  use GenServer

  alias FermixCore.Memory.ConversationStore
  alias FermixCore.Memory.Repo
  alias FermixCore.Timeouts

  require Logger

  @task_supervisor Module.concat(__MODULE__, Tasks)

  @operations [:insert, :delete, :replace, :load]

  # How often a step whose Repo is not running looks for it again
  # (`wait_for_repo/2`).
  @repo_poll_ms 25

  @type key :: ConversationStore.conversation_key()
  # The store that queued a step, which its answer goes to, rides with it.
  @type step :: %{
          required(:operation) => :insert | :delete | :replace | :load,
          required(:store) => pid(),
          optional(atom()) => term()
        }

  defguardp is_key(key)
            when is_tuple(key) and tuple_size(key) == 3 and is_binary(elem(key, 0)) and
                   is_binary(elem(key, 1))

  defguardp is_step(step)
            when is_map_key(step, :operation) and is_map_key(step, :store) and
                   :erlang.map_get(:operation, step) in @operations and
                   is_pid(:erlang.map_get(:store, step))

  @doc """
  The writer and its task supervisor, under one supervisor that ends both
  when either ends (`:one_for_all`, no restarts). `name:` is the writer's
  registered name and `task_supervisor:` its task supervisor's, each
  defaulting to the application's.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor
    }
  end

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) when is_list(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    tasks = Keyword.get(opts, :task_supervisor, @task_supervisor)

    children = [
      {Task.Supervisor, name: tasks},
      %{id: :writer, start: {GenServer, :start_link, [__MODULE__, tasks, [name: name]]}}
    ]

    Supervisor.start_link(children, strategy: :one_for_all, max_restarts: 0)
  end

  @doc """
  Queues `step` behind the conversation's earlier steps. It returns at once:
  the step runs once every step queued before it for `key` has ended.
  """
  @spec enqueue(GenServer.server(), key(), step()) :: :ok
  def enqueue(writer, key, step) when is_key(key) and is_step(step) do
    GenServer.cast(writer, {:enqueue, key, step})
  end

  # --- GenServer Callbacks ---

  @impl true
  def init(tasks) when is_atom(tasks) do
    # Per conversation with a step running: that step, its task, and the
    # steps queued behind it, in the order they came.
    {:ok, %{tasks: tasks, queues: %{}}}
  end

  # This process takes no call. `GenServer`'s default raises on one, which
  # would end it and restart every child after it, so a call is answered.
  @impl true
  def handle_call(request, _from, state) do
    Logger.error("history writer received an unexpected call: #{inspect(request)}")
    {:reply, {:error, :unexpected_call}, state}
  end

  @impl true
  def handle_cast({:enqueue, key, step}, state) when is_key(key) and is_step(step) do
    case Map.fetch(state.queues, key) do
      {:ok, running} ->
        queued = %{running | pending: :queue.in(step, running.pending)}
        {:noreply, put_in(state, [:queues, key], queued)}

      :error ->
        {:noreply, start_next_step(state, key, :queue.from_list([step]))}
    end
  end

  def handle_cast(request, state) do
    Logger.error("history writer received an unexpected cast: #{inspect(request)}")
    {:noreply, state}
  end

  # A step's task answered: the next step of its conversation starts.
  @impl true
  def handle_info({ref, result}, state) when is_reference(ref) do
    case running_step(state, ref) do
      {key, running} ->
        Process.demonitor(ref, [:flush])
        answer(running.step, key, result)
        {:noreply, start_next_step(state, key, running.pending)}

      nil ->
        Logger.error("history writer got an answer for no step: #{inspect(ref)}")
        {:noreply, state}
    end
  end

  # A step's task ended without answering: said here, and the next starts.
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case running_step(state, ref) do
      {key, running} ->
        log_step_exit(key, reason)
        answer(running.step, key, {:error, {:exit, reason}})
        {:noreply, start_next_step(state, key, running.pending)}

      nil ->
        Logger.error("history writer got a DOWN for no step: #{inspect(reason)}")
        {:noreply, state}
    end
  end

  def handle_info(message, state) do
    Logger.error("history writer received an unexpected message: #{inspect(message)}")
    {:noreply, state}
  end

  # A load's rows, or its failure, go back to the store that asked, and a
  # write that failed for good is reported to the store that queued it. This
  # process sends both, so the store takes them in the order they were sent:
  # a failure reported ahead of a load's answer is one the load read past.
  # A store that has died since takes nothing, and needs nothing: a load of
  # the conversation by the store after it is queued behind the failed step.
  defp answer(%{operation: :load, store: store}, key, result),
    do: send(store, {:history_loaded, key, result})

  defp answer(%{operation: operation, store: store}, key, {:error, _reason}),
    do: send(store, {:history_write_failed, key, operation})

  defp answer(_write, _key, :ok), do: :ok

  defp running_step(state, ref),
    do: Enum.find(state.queues, fn {_key, running} -> running.task.ref == ref end)

  # Starts the first of `pending`, or forgets the conversation's queue when
  # there is none.
  defp start_next_step(state, key, pending) do
    case :queue.out(pending) do
      {:empty, _pending} ->
        %{state | queues: Map.delete(state.queues, key)}

      {{:value, step}, rest} ->
        task = Task.Supervisor.async_nolink(state.tasks, fn -> run_step(step) end)
        put_in(state, [:queues, key], %{task: task, step: step, pending: rest})
    end
  end

  defp log_step_exit({channel, chat_id, _thread_scope}, reason) do
    Logger.error(
      "conversation durable write step for #{channel}/#{chat_id} exited: #{inspect(reason)}"
    )
  end

  # --- A step, in its task ---

  # The step, with how many times it may look for a Repo that is not running
  # (`wait_for_repo/2`): the limit its store gave it, in looks.
  defp run_step(step) do
    looks = div(step.repo_wait_ms + @repo_poll_ms - 1, @repo_poll_ms)
    run(Map.put(step, :repo_looks_left, looks))
  end

  # A load reads what the store's cold load reads, from a Repo that keeps a
  # store, and nothing from one that keeps none; an exit there (the
  # storage-on question, or a read past its bound) is the load's failure.
  defp run(%{operation: :load} = step) do
    case safe_load(step) do
      :storage_off -> ConversationStore.read_stored_history(%{step | repo: nil})
      :repo_away -> wait_for_repo(step, &run/1)
      answer -> answer
    end
  end

  defp run(%{operation: :insert} = ctx), do: do_persist_message(ctx, 1)
  defp run(ctx), do: do_persist_history_operation(ctx, 1)

  defp safe_load(step) do
    with_configured_repo(step.repo, &ConversationStore.read_stored_history(%{step | repo: &1}))
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  # A step whose Repo is not running waits for it. That is no refused write
  # and spends no attempt: the Repo died, or it restarts behind this writer,
  # and the step was taken. Nothing tells a process that a name is registered
  # again, so the step looks every `@repo_poll_ms` and runs as soon as the
  # Repo is there. The wait is bounded by the limit its store gave the step
  # (the application's gives `Timeouts.repo_return/0`; a store with no tree
  # to bring its Repo back gives none): a Repo still away when it is spent
  # has failed the step for good, which is said here and answered like any
  # other failure. One rule for a write and a load alike.
  defp wait_for_repo(%{repo_looks_left: looks} = step, again) when looks > 0 do
    Process.sleep(@repo_poll_ms)
    again.(%{step | repo_looks_left: looks - 1})
  end

  defp wait_for_repo(step, _again) do
    :ok = wait_expired(step.repo_wait_ms)
    %{channel: channel, chat_id: chat_id} = conversation(step)

    Logger.error(
      "conversation durable #{step.operation} failed for #{channel}/#{chat_id}: " <>
        "its Repo was not running"
    )

    {:error, :repo_not_running}
  end

  # A step given no time to wait has waited for nothing, and nothing expired.
  defp wait_expired(0), do: :ok

  defp wait_expired(wait_ms) do
    {:error, {:timeout, :repo_return, ^wait_ms}} = Timeouts.expired(:repo_return, wait_ms)
    :ok
  end

  # An insert names its conversation in its row, every other step in its
  # selector.
  defp conversation(%{operation: :insert, attrs: attrs}), do: attrs
  defp conversation(%{selector: selector}), do: selector

  defp do_persist_message(ctx, attempt) do
    start = System.monotonic_time()

    case safe_insert_message(ctx.repo, ctx.attrs) do
      {:ok, _message} ->
        emit_persist_telemetry(ctx.attrs, attempt, elapsed_us(start), :ok, nil)

      :storage_off ->
        :ok

      :repo_away ->
        wait_for_repo(ctx, &do_persist_message(&1, attempt))

      {:error, :disabled} ->
        emit_persist_telemetry(ctx.attrs, attempt, elapsed_us(start), :disabled, :disabled)

      {:error, reason} ->
        duration_us = elapsed_us(start)
        emit_persist_telemetry(ctx.attrs, attempt, duration_us, :error, reason)
        retry_or_log_persist_failure(ctx, attempt, reason)
    end
  end

  # A durable step is a background task nobody waits on, so its Repo call
  # waits its turn in the Repo's queue with no deadline: a call that timed out
  # would still run when the Repo reached it (`Repo.periodic_opts/2`), and the
  # retry would write it a second time. A Repo that dies mid-call still exits
  # the call, and the bounded retry covers it. Each attempt first asks the
  # Repo whether it keeps a store (`configured_repo/1`): an exit there is the
  # attempt's and is retried too; one that keeps none writes nothing.
  defp safe_insert_message(repo, attrs) do
    with_configured_repo(repo, &Repo.insert_message(attrs, server: &1, timeout: :infinity))
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp safe_delete_messages(repo, selector) do
    with_configured_repo(repo, &Repo.delete_messages(selector, server: &1, timeout: :infinity))
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp safe_replace_messages(repo, selector, rows, checkpoint) do
    with_configured_repo(
      repo,
      &Repo.replace_messages(selector, rows, checkpoint, server: &1, timeout: :infinity)
    )
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  # What every step's Repo work goes through. A Repo under a name that is not
  # running exits the call made to it, the question first: that is the Repo
  # away (`wait_for_repo/2`), neither storage turned off nor a failed attempt.
  # A pid is a Repo its owner handed over; one that has ended does not return.
  defp with_configured_repo(repo, work) do
    case configured_repo(repo) do
      nil -> :storage_off
      server -> work.(server)
    end
  catch
    :exit, {:noproc, {GenServer, :call, [^repo | _call]}} when is_atom(repo) -> :repo_away
  end

  defp configured_repo(repo) when is_pid(repo), do: repo

  defp configured_repo(repo) when is_atom(repo) do
    if Repo.enabled?(server: repo), do: repo
  end

  defp do_persist_history_operation(ctx, attempt) do
    case safe_history_operation(ctx) do
      :ok ->
        :ok

      :storage_off ->
        :ok

      :repo_away ->
        wait_for_repo(ctx, &do_persist_history_operation(&1, attempt))

      {:error, :disabled} ->
        Logger.debug(
          "conversation durable #{ctx.operation} skipped because repo is disabled for #{ctx.selector.channel}/#{ctx.selector.chat_id}"
        )

      {:error, reason} ->
        retry_or_log_history_failure(ctx, attempt, reason)
    end
  end

  defp safe_history_operation(%{operation: :delete} = ctx) do
    safe_delete_messages(ctx.repo, ctx.selector)
  end

  defp safe_history_operation(%{operation: :replace} = ctx) do
    safe_replace_messages(ctx.repo, ctx.selector, ctx.attrs, ctx.checkpoint)
  end

  defp retry_or_log_persist_failure(ctx, attempt, reason) do
    if attempt < ctx.max_attempts do
      delay_ms = retry_delay_ms(ctx.retry_initial_ms, attempt)

      Logger.warning(
        "conversation durable write failed; retrying attempt #{attempt + 1}/#{ctx.max_attempts} for #{ctx.attrs.channel}/#{ctx.attrs.chat_id}: #{inspect(reason)}"
      )

      if delay_ms > 0 do
        Process.sleep(delay_ms)
      end

      do_persist_message(ctx, attempt + 1)
    else
      Logger.error(
        "conversation durable write failed after #{attempt} attempts for #{ctx.attrs.channel}/#{ctx.attrs.chat_id}: #{inspect(reason)}"
      )

      {:error, reason}
    end
  end

  defp retry_or_log_history_failure(ctx, attempt, reason) do
    if attempt < ctx.max_attempts do
      delay_ms = retry_delay_ms(ctx.retry_initial_ms, attempt)

      Logger.warning(
        "conversation durable #{ctx.operation} failed; retrying attempt #{attempt + 1}/#{ctx.max_attempts} for #{ctx.selector.channel}/#{ctx.selector.chat_id}: #{inspect(reason)}"
      )

      if delay_ms > 0 do
        Process.sleep(delay_ms)
      end

      do_persist_history_operation(ctx, attempt + 1)
    else
      Logger.error(
        "conversation durable #{ctx.operation} failed after #{attempt} attempts for #{ctx.selector.channel}/#{ctx.selector.chat_id}: #{inspect(reason)}"
      )

      {:error, reason}
    end
  end

  defp retry_delay_ms(initial_ms, attempt) do
    initial_ms * Integer.pow(2, max(attempt - 1, 0))
  end

  defp emit_persist_telemetry(attrs, attempt, duration_us, status, reason) do
    metadata = %{
      channel: attrs.channel,
      chat_id: attrs.chat_id,
      role: attrs.role,
      kind: attrs.kind,
      attempt: attempt,
      status: status,
      reason: reason
    }

    :telemetry.execute(
      [:fermix, :memory, :message_persist],
      %{count: 1, duration_us: duration_us},
      metadata
    )
  end

  defp elapsed_us(start) do
    System.monotonic_time()
    |> Kernel.-(start)
    |> System.convert_time_unit(:native, :microsecond)
  end
end
