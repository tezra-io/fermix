defmodule FermixCore.Coding.Executor.Login do
  @moduledoc """
  One native sign-in attempt on this computer: with a code the owner enters on
  the vendor's page, or in the owner's browser. The harness does the signing in
  (`c:FermixCore.Coding.Harness.login/2`), and one that has no such answer is
  signed in on its own computer only.
  Only the initiating device connection sees the vendor challenge. Neither
  the vendor login ID nor a credential can be retrieved from a status page.
  The end of the process that began it withdraws the attempt, never an active
  coding turn.

  A browser sign-in ends at an address on this computer, where the program waits
  for it. A browser on another computer cannot reach that, so the app there hands
  its answer to `callback/4`, which passes it on.
  """

  use GenServer
  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol
  require Logger

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Start a sign-in, by `:method`: a `:device_code`, unless told, or the `:browser`."
  @spec begin(String.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, atom()}
  def begin(vendor, device, opts \\ [])
      when is_binary(device) and byte_size(device) > 0 and is_list(opts) do
    cond do
      not Harnesses.can?(vendor, :login) -> {:error, :host_sign_in_required}
      Keyword.get(opts, :deployment, :owner) != :owner -> {:error, :not_permitted}
      true -> ask(opts, {:begin, Harnesses.fetch!(vendor), device, opts})
    end
  end

  @spec cancel(String.t(), String.t(), keyword()) :: :ok | {:error, atom()}
  def cancel(id, device, opts \\ []) when is_binary(id) and is_binary(device) and is_list(opts),
    do: ask(opts, {:cancel, id, device})

  @doc """
  The answer the owner's browser was sent back with, as its raw query. One that
  answers another sign-in is refused and this one waits on. The first that
  answers this one goes to the program, whose own word then ends the attempt.
  """
  @spec callback(String.t(), String.t(), String.t(), keyword()) :: :ok | {:error, atom()}
  def callback(id, device, query, opts \\ [])
      when is_binary(id) and is_binary(device) and is_binary(query) and is_list(opts),
      do: ask(opts, {:callback, id, device, query})

  @doc "Follow the process that holds the attempts, which end with it."
  @spec monitor(keyword()) :: reference()
  def monitor(opts) when is_list(opts), do: opts |> server() |> Process.monitor()

  defp server(opts), do: Keyword.get(opts, :server, __MODULE__)

  # The exit of a call names what was asked, the browser's answer included,
  # so it is caught here and never becomes the asker's own.
  defp ask(opts, message) do
    GenServer.call(server(opts), message)
  catch
    :exit, _reason ->
      Logger.error("The coding sign-in process did not answer")
      {:error, :login_failed}
  end

  @impl true
  def init(opts),
    do:
      {:ok,
       %{supervisor: Keyword.get(opts, :task_supervisor, FermixCore.TaskSupervisor), pending: nil}}

  @impl true
  def handle_call({:begin, harness, device, opts}, {owner, _}, %{pending: nil} = state) do
    broker = self()
    id = Protocol.id()
    work = fn -> attempt(harness, broker, id, opts) end
    task = Task.Supervisor.async_nolink(state.supervisor, work)

    pending = %{
      id: id,
      harness: harness,
      owner: owner,
      device: device,
      monitor: Process.monitor(owner),
      task: task,
      stream: nil,
      takes: nil,
      cancelled: false
    }

    {:reply, {:ok, id}, %{state | pending: pending}}
  end

  def handle_call({:begin, _, _, _}, _, state), do: {:reply, {:error, :login_pending}, state}

  def handle_call(
        {:cancel, id, device},
        {owner, _},
        %{pending: %{id: id, device: device, owner: owner} = p} = state
      ),
      do: {:reply, :ok, %{state | pending: stop(p)}}

  def handle_call({:cancel, _, _}, _from, state), do: {:reply, {:error, :not_found}, state}

  def handle_call(
        {:callback, id, device, query},
        {owner, _},
        %{pending: %{id: id, device: device, owner: owner, cancelled: false, takes: takes} = p} =
          state
      )
      when takes != nil do
    case hand_over(state.supervisor, id, takes, query) do
      :ok -> {:reply, :ok, %{state | pending: %{p | takes: :answered}}}
      {:error, why} -> {:reply, {:error, why}, state}
    end
  end

  def handle_call({:callback, _, _, _}, _from, state), do: {:reply, {:error, :not_found}, state}

  # A crash report shows neither the browser's answer nor what it must match.
  @impl true
  def format_status(status) when is_map(status),
    do: status |> Map.replace(:state, :private) |> Map.replace(:message, :private)

  @impl true
  def handle_info({:challenge, id, challenge}, %{pending: %{id: id} = p} = state) do
    next = %{p | stream: challenge.stream, takes: challenge.takes}

    if p.cancelled do
      {:noreply, %{state | pending: stop(next)}}
    else
      send(p.owner, {:coding_login, id, {:challenge, challenge.given}})
      {:noreply, %{state | pending: next}}
    end
  end

  # The browser has been answered, so no other answer will come.
  def handle_info({:undelivered, id, why}, %{pending: %{id: id, cancelled: false} = p} = state) do
    Logger.warning("#{p.harness.label()} took no answer to its browser sign-in: #{why}")
    {:noreply, %{state | pending: %{stop(p) | takes: :lost}}}
  end

  def handle_info({ref, result}, %{pending: %{task: %{ref: ref}} = p} = state) do
    Process.demonitor(ref, [:flush])
    finish(state, p, result)
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{pending: %{monitor: ref} = p} = state),
    do: {:noreply, %{state | pending: stop(p)}}

  def handle_info({:DOWN, ref, :process, _, _}, %{pending: %{task: %{ref: ref}} = p} = state),
    do: finish(state, p, {:error, :login_failed})

  def handle_info(_, state), do: {:noreply, state}

  defp stop(p) do
    if p.stream, do: send(p.task.pid, {:cancel_login, p.stream})
    %{p | cancelled: true}
  end

  defp finish(state, p, result) do
    Process.demonitor(p.monitor, [:flush])
    send(p.owner, {:coding_login, p.id, ended(p, result)})
    {:noreply, %{state | pending: nil}}
  end

  defp ended(%{takes: :lost}, {:error, _}), do: {:error, :login_failed}
  defp ended(_pending, result), do: result

  defp attempt(harness, broker, id, opts) do
    Process.flag(:sensitive, true)

    show = fn challenge ->
      send(broker, {:challenge, id, challenge})
      :ok
    end

    with {:ok, account} <- harness.login(show, opts),
         do: signed_in(Host.record(harness.name(), account, opts))
  end

  # Code follows whatever account the CLI is signed in to, so the finished
  # sign-in names it only by its label, as a check does.
  defp signed_in(%{ready: true} = record), do: {:ok, Map.delete(record, :account_id)}
  defp signed_in(%{state: error}), do: {:error, error}

  # Passed on by a process of its own, so that a program which takes its time over
  # the answer keeps no other question waiting.
  defp hand_over(_supervisor, _id, :answered, _query), do: :ok

  defp hand_over(supervisor, id, takes, query) do
    with {:ok, pass_on} <- takes.(query) do
      broker = self()
      {:ok, _} = Task.Supervisor.start_child(supervisor, fn -> deliver(broker, id, pass_on) end)
      :ok
    end
  end

  # What the program makes of an answer it took, it says itself. It waits on after
  # one it did not, which this attempt then ends.
  defp deliver(broker, id, pass_on) do
    Process.flag(:sensitive, true)

    with {:error, why} <- pass_on.(), do: send(broker, {:undelivered, id, why})
  end
end
