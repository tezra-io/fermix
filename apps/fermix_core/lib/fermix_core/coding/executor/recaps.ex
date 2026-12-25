defmodule FermixCore.Coding.Executor.Recaps do
  @moduledoc """
  Has the sessions of this computer asked for the recaps they owe
  (`Store.Recaps`), and what they answer sent home. The store says which
  sessions and when; this looks twice a minute, asks two of them at once
  (`Executor.Recap`), and holds nothing of an answer.

  It works without the home: an answer waits in the store's journal until the
  home has it. While Code is switched off nothing is asked.
  """
  use GenServer
  require Logger

  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Recap
  alias FermixCore.Coding.Home.Follow
  alias FermixCore.Coding.Telemetry
  alias FermixCore.Harness.Config
  alias FermixCore.Harness.MachineStore

  @every_ms 30_000
  @at_once 2

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @impl true
  def init(opts) do
    state = %{
      opts: Keyword.drop(opts, [:name, :every_ms]),
      tasks: Keyword.get(opts, :task_supervisor, FermixCore.TaskSupervisor),
      every_ms: Keyword.get(opts, :every_ms, @every_ms),
      # The look that runs.
      look: nil,
      # Whether the last look failed, so a store that stays shut is told of once.
      failing: false,
      # The sessions being asked, by their task.
      jobs: %{},
      timer: nil
    }

    {:ok, arm(state)}
  end

  @impl true
  def handle_info({:tick, token}, %{timer: token} = state),
    do: {:noreply, %{state | timer: nil} |> look() |> arm()}

  def handle_info({ref, found}, %{look: ref} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, looked(%{state | look: nil}, found)}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{look: ref} = state),
    do: {:noreply, looked(%{state | look: nil}, {:error, {:stopped, reason}})}

  def handle_info({ref, _done}, %{jobs: jobs} = state) when is_map_key(jobs, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, look(%{state | jobs: Map.delete(jobs, ref)})}
  end

  # The try was counted as it was handed out, so the store asks once more.
  def handle_info({:DOWN, ref, :process, _, _reason}, %{jobs: jobs} = state)
      when is_map_key(jobs, ref) do
    Logger.error("The recap of coding session #{jobs[ref]} stopped while it was asked")
    {:noreply, look(%{state | jobs: Map.delete(jobs, ref)})}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp arm(state) do
    token = make_ref()
    Process.send_after(self(), {:tick, token}, state.every_ms)
    %{state | timer: token}
  end

  defp look(%{look: nil, jobs: jobs, opts: opts} = state) when map_size(jobs) < @at_once do
    free = @at_once - map_size(jobs)
    %{ref: ref} = Task.Supervisor.async_nolink(state.tasks, fn -> due(opts, free) end)
    %{state | look: ref}
  end

  defp look(state), do: state

  # No coding agent on this computer, or none used here yet: nothing is owed.
  defp looked(state, {:error, :no_coding_agent}), do: looked(state, {:ok, []})

  defp looked(%{failing: true} = state, {:ok, due}) do
    Logger.info("Coding sessions are asked for their recaps again")
    looked(%{state | failing: false}, {:ok, due})
  end

  defp looked(state, {:ok, due}), do: Enum.reduce(due, state, &ask/2)

  defp looked(state, {:error, reason}) do
    unless state.failing,
      do: Logger.warning("Coding sessions could not be asked for recaps: #{inspect(reason)}")

    %{state | failing: true}
  end

  defp ask(job, %{opts: opts} = state) do
    %{ref: ref} = Task.Supervisor.async_nolink(state.tasks, fn -> asked(job, opts) end)
    %{state | jobs: Map.put(state.jobs, ref, job.task_id)}
  end

  defp due(opts, free) do
    if Keyword.get(opts, :enabled?, &Config.enabled?/0).(),
      do: store(opts, {:recaps, {:claim, free}}),
      else: {:ok, []}
  end

  # --- one session ------------------------------------------------------------------

  defp asked(job, opts) do
    Process.flag(:sensitive, true)
    started = System.monotonic_time(:millisecond)
    ask = Keyword.get(opts, :ask, &Recap.ask/3)

    with {:ok, executor} <- store(opts, :executor_id) do
      s = scope(job, executor, opts)
      said = ask.(s, job, Keyword.get(opts, :vendor_opts, []) ++ Keyword.take(opts, [:worker]))
      {word, reason} = kept(said, job, opts)
      if word in [:told, :given_up], do: tell(s)
      ms = System.monotonic_time(:millisecond) - started
      Telemetry.recap(point(job, word, reason, said), ms)
    end
  end

  defp scope(job, executor, opts) do
    %{
      store: Keyword.get(opts, :store, MachineStore),
      home: job.home,
      owner: job.owner,
      executor_id: executor,
      opts: opts
    }
  end

  # What came of the try, in the store's word, and why there was no recap.
  defp kept({:ok, answer}, job, opts), do: settled({:answered, job, answer}, nil, job, opts)
  defp kept(:later, job, opts), do: settled({:later, job}, nil, job, opts)

  defp kept({:error, reason}, job, opts) do
    Logger.info("No recap of coding session #{job.task_id} yet: #{inspect(reason)}")
    settled({:failed, job}, reason, job, opts)
  end

  defp settled(op, why, job, opts) do
    case store(opts, {:recaps, op}) do
      {:ok, word} ->
        {word, why}

      {:error, reason} ->
        Logger.warning(
          "The recap of coding session #{job.task_id} was not kept: #{inspect(reason)}"
        )

        {:unsaved, reason}
    end
  end

  # The home of this computer takes the change in now, and a linked one's
  # standing watch brings it.
  defp tell(s) do
    :ok = Follow.reconcile(s.opts)
    Activity.signal(s.opts, {:index, s.home, s.owner}, {:coding_index, s.executor_id})
  end

  defp point(job, word, reason, said) do
    tokens = with {:ok, %{tokens: %{} = tokens}} <- said, do: tokens, else: (_ -> %{})

    %{
      task_id: job.task_id,
      vendor: job.agent,
      model: job.model,
      state: word,
      attempt: job.attempts,
      reason: reason,
      tokens: tokens
    }
  end

  defp store(opts, op),
    do: MachineStore.operation(op, server: Keyword.get(opts, :store, MachineStore))
end
