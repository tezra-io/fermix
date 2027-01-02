defmodule FermixCore.Coding.Executor.Delivery do
  @moduledoc """
  Hands each message that waits (`Store.Messages`) to the session it is for:
  into the turn that runs there, as a steer (`Live.deliver/2`), or as the first
  words of a turn it starts (`Execution.message/2`), under the access of the
  device whose turn sent it, checked again here (`Executor.Grant`). A message
  that waiting would not help, or that waited a day, goes back to its sender
  with the reason. An answer or a notice is owed to its session, and nobody
  waits to hear that it is lost, so it waits for as long as that session is there
  and not archived. While only the person can make way for it, the messages behind
  it go back, as each would if it were the first.

  It looks when it is told to (`Activity.look/1`), once as the engine starts,
  and every thirty seconds while a message waits that could go, since nothing
  tells of a folder another run leaves or a session another app closes. The store
  says what waits and for whom, so this holds the IDs of sessions and nothing of a
  message. The work runs in tasks, one at a time for a session.

  A session that only the person can make way for is tried again when this is
  told to look, as a sign-in found ready and a folder's approval do, and by the
  clock only every ten minutes: a try can start a CLI to ask for its sign-in, and
  an answer can wait for weeks.
  """
  use GenServer
  require Logger

  alias FermixCoding.SessionMessage
  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Execution
  alias FermixCore.Coding.Executor.Grant
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Executor.SessionTools
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Telemetry
  alias FermixCore.Harness.MachineStore

  @every_ms 30_000
  @at_once 4
  # How many of those looks pass by a session only the person can make way for.
  @held_looks 20

  # What only the person can put right, so waiting would not help: the folder,
  # the agent or its sign-in, or the session and its settings.
  @lasting ~w(access_required folder_unavailable folder_unreadable folder_changed protected_root
              unknown_folder cli_unavailable unverified_cli agent_not_set_up signed_out
              authentication_required forbidden missing_native_session not_found
              permission_required permission_unavailable invalid_permission invalid_model
              invalid_effort model_limit ultracode_unavailable fast_unavailable
              vendor_config_changed ambiguous_config config_too_large config_unverifiable
              resume_unconfirmed)a

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @impl true
  def init(opts) do
    registry = Keyword.get(opts, :registry, FermixCore.Coding.Registry)
    {:ok, _} = Registry.register(registry, Activity.messages_key(), :delivery)

    state = %{
      opts: Keyword.drop(opts, [:name, :every_ms]),
      tasks: Keyword.get(opts, :task_supervisor, FermixCore.TaskSupervisor),
      every_ms: Keyword.get(opts, :every_ms, @every_ms),
      # The look that runs, and whether another was asked for meanwhile.
      look: nil,
      again: false,
      # Whether the last look failed, so a store that stays shut is told of once.
      failing: false,
      # The sessions being handed a message, by their task, and those next.
      jobs: %{},
      queue: [],
      # The sessions at work whose message was asked after meanwhile.
      asked: MapSet.new(),
      # Those only the person can make way for, by the ticks left to the next try.
      held: %{},
      timer: nil
    }

    {:ok, state, {:continue, :look}}
  end

  @impl true
  def handle_continue(:look, state), do: {:noreply, look(state)}

  @impl true
  def handle_info(:look, state), do: {:noreply, look(%{state | held: %{}})}

  def handle_info({:tick, token}, %{timer: token} = state) do
    held = for {to, left} <- state.held, left > 1, into: %{}, do: {to, left - 1}
    {:noreply, look(%{state | timer: nil, held: held})}
  end

  def handle_info({ref, found}, %{look: ref} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, looked(%{state | look: nil}, found)}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{look: ref} = state),
    do: {:noreply, looked(%{state | look: nil}, {:error, {:stopped, reason}})}

  def handle_info({ref, came}, %{jobs: jobs} = state) when is_map_key(jobs, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, done(state, ref, came)}
  end

  def handle_info({:DOWN, ref, :process, _, _reason}, %{jobs: jobs} = state)
      when is_map_key(jobs, ref) do
    Logger.error(
      "Coding message to session #{jobs[ref]}: its delivery stopped; it is tried again"
    )

    {:noreply, done(state, ref, :waits)}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp look(%{look: nil, opts: opts} = state) do
    %{ref: ref} = Task.Supervisor.async_nolink(state.tasks, fn -> messages(opts, :due) end)
    %{state | look: ref, again: false}
  end

  defp look(state), do: %{state | again: true}

  # No coding agent on this computer, or none used here yet: no store holds a
  # message, and the first one written has this look again.
  defp looked(state, {:error, :no_coding_agent}), do: looked(state, {:ok, []})

  defp looked(%{failing: true} = state, {:ok, due}) do
    Logger.info("Coding messages are looked at again")
    looked(%{state | failing: false}, {:ok, due})
  end

  defp looked(state, {:ok, due}) do
    {asked, free} = Enum.split_with(due, &(&1 in Map.values(state.jobs)))
    queue = Enum.reject(free, &is_map_key(state.held, &1))
    state = %{state | queue: queue, asked: MapSet.new(asked)} |> run() |> arm(due != [])
    if state.again, do: look(state), else: state
  end

  defp looked(state, {:error, reason}) do
    unless state.failing,
      do: Logger.warning("Coding messages could not be looked at: #{inspect(reason)}")

    arm(%{state | again: false, failing: true}, true)
  end

  # What a session's message came to can let its next one be handed over.
  defp done(state, ref, came) do
    {to, jobs} = Map.pop(state.jobs, ref)
    asked = MapSet.member?(state.asked, to)
    # A look that was asked for since this try began is to try once more.
    held =
      if came in [:held, :alone] and not asked and is_nil(state.look),
        do: %{to => @held_looks},
        else: %{}

    state = %{state | jobs: jobs, asked: MapSet.delete(state.asked, to)}
    state = run(%{state | held: Map.merge(state.held, held)})
    if asked or came in [:moved, :alone], do: look(state), else: state
  end

  defp run(%{queue: [to | queue], jobs: jobs} = state) when map_size(jobs) < @at_once do
    opts = state.opts
    %{ref: ref} = Task.Supervisor.async_nolink(state.tasks, fn -> hand_over(opts, to) end)
    run(%{state | queue: queue, jobs: Map.put(jobs, ref, to)})
  end

  defp run(state), do: state

  defp arm(state, false), do: state
  defp arm(%{timer: token} = state, true) when is_reference(token), do: state

  defp arm(state, true) do
    token = make_ref()
    Process.send_after(self(), {:tick, token}, state.every_ms)
    %{state | timer: token}
  end

  # --- one message ----------------------------------------------------------------

  # The session's oldest message, by what the store says of both now: `:moved`
  # when it is closed and the next may go, `:held` when only the person can make
  # way for it, `:alone` when so and what waited behind it went back, and
  # `:waits` for all else.
  defp hand_over(opts, to) do
    Process.flag(:sensitive, true)

    case messages(opts, {:next, to}) do
      {:ok, nil} -> :waits
      {:ok, message} -> message |> Map.put(:to_task, to) |> deliver(opts)
      {:error, reason} -> unsettled(to, reason)
    end
  end

  defp deliver(%{expired: true} = m, opts),
    do: returned(m, :expired, "It waited a day, and that session could not take it.", opts)

  defp deliver(%{archived: true} = m, opts),
    do: returned(m, :archived, "The person archived that session.", opts)

  defp deliver(%{standing: {:waits, why}} = m, opts), do: waits(m, why, opts)
  defp deliver(%{standing: {:refused, reason}} = m, opts), do: refused(m, reason, opts)

  defp deliver(m, opts) do
    case Grant.resume(m.binding, opts) do
      {:ok, scope} ->
        handed(m, scope, opts)

      {:error, reason} ->
        if Grant.ended?(reason), do: closed(m, opts), else: waits(m, reason, opts)
    end
  end

  defp handed(m, scope, opts) do
    with {:ok, text} <- wrapped(m, scope),
         message = %{message_id: m.message_id, task_id: m.to_task, text: text},
         {:error, reason} <- given(m.standing, scope, message) do
      refused(m, reason, opts)
    else
      {:error, reason} -> waits(m, reason, opts)
      _given -> :waits
    end
  end

  defp given(:running, scope, message), do: Live.deliver(scope, message)
  defp given(:idle, scope, message), do: Execution.message(scope, message)

  defp wrapped(m, scope) do
    with {:ok, labels} <- SessionTools.labels(scope) do
      from =
        m.sender
        |> Map.take([:task_id, :title, :agent])
        |> Map.merge(Map.take(m, [:kind, :reply]))
        |> Map.merge(%{project: labels[m.sender.project_id], working: m.standing == :running})

      {:ok, SessionMessage.wrap(from, m.text)}
    end
  end

  defp refused(m, reason, opts) do
    cond do
      about(reason) not in @lasting -> waits(m, reason, opts)
      m.kind == "message" -> returned(m, reason, sentence(reason), opts)
      true -> held(m, reason, opts)
    end
  end

  # What stands against a further folder of that session is as lasting as against its own.
  defp about({:extra_folder, reason, _folder}), do: reason
  defp about(reason), do: reason

  defp held(m, reason, opts) do
    case messages(opts, {:hold, m.message_id, word(reason), sentence(reason)}) do
      {:ok, []} ->
        :held

      {:ok, points} ->
        :moved = ended(m, {:ok, points}, opts)
        :alone

      {:error, failure} ->
        unsettled(m.to_task, failure)
    end
  end

  # The store keeps why a message still waits, for whoever reads its rows.
  defp waits(m, reason, opts) do
    with {:error, failure} <- messages(opts, {:refused, m.message_id, word(reason)}),
         do: unsettled(m.to_task, failure)

    :waits
  end

  defp returned(m, reason, sentence, opts),
    do: ended(m, messages(opts, {:return, m.message_id, word(reason), sentence}), opts)

  # The access the message was sent under is gone. What else waits under it
  # goes with it, and no session is told.
  defp closed(m, opts), do: ended(m, messages(opts, {:close, m.message_id}), opts)

  defp ended(m, {:ok, points}, opts) do
    Enum.each(points, &Telemetry.message/1)
    # The row of each sender no longer names this session as one it waits for.
    event = {:coding_index, m.binding["executor_id"]}
    :ok = Activity.signal(opts, {:index, m.home, m.owner}, event)
    :moved
  end

  defp ended(m, {:error, reason}, _opts), do: unsettled(m.to_task, reason)

  defp unsettled(to, reason) do
    Logger.warning("Coding message to session #{to} waits: #{inspect(reason)}")
    :waits
  end

  defp messages(opts, op),
    do: MachineStore.operation({:message, op}, server: Keyword.get(opts, :store, MachineStore))

  # Fermix's own word for a refusal, never what a fault carries with it.
  defp word(reason) when is_binary(reason), do: reason
  defp word(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp word({:extra_folder, reason, _folder}), do: word(reason)
  defp word(reason) when is_tuple(reason), do: word(elem(reason, 0))
  defp word(_reason), do: "operation_failed"

  # Why it came back, for the agent that sent it.
  defp sentence(:permission_required),
    do:
      "Fermix has yet to run that session, so the person must first choose its permissions there."

  defp sentence(:not_found), do: "That session is gone."
  defp sentence(reason), do: Protocol.error(nil, reason).message
end
