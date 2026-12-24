defmodule FermixCore.Coding.Executor.Login do
  @moduledoc """
  One native device-code attempt on this computer's Codex profile.
  Only the initiating device connection sees the vendor challenge. Neither
  the vendor login ID nor a credential can be retrieved from a status page.
  The end of the process that began it withdraws the attempt, never an active
  coding turn.
  """

  use GenServer
  alias FermixCore.Coding.Executor.CodexRPC
  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.Vendors

  @url "https://auth.openai.com/codex/device"
  @lifetime 10 * 60_000
  # The CLI ended by itself, so its code went with it and none is to cancel.
  @gone [:cli_exited, :worker_lost]

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @spec begin(String.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, atom()}
  def begin(vendor, device, opts \\ [])

  def begin("claude", device, opts) when is_binary(device) and is_list(opts),
    do: {:error, :host_sign_in_required}

  def begin("codex", device, opts)
      when is_binary(device) and byte_size(device) > 0 and is_list(opts) do
    if Keyword.get(opts, :deployment, :owner) == :owner,
      do: GenServer.call(Keyword.get(opts, :server, __MODULE__), {:begin, device, opts}),
      else: {:error, :not_permitted}
  end

  @spec cancel(String.t(), String.t(), keyword()) :: :ok | {:error, atom()}
  def cancel(id, device, opts \\ []) when is_binary(id) and is_binary(device) and is_list(opts),
    do: GenServer.call(Keyword.get(opts, :server, __MODULE__), {:cancel, id, device})

  @impl true
  def init(opts),
    do:
      {:ok,
       %{supervisor: Keyword.get(opts, :task_supervisor, FermixCore.TaskSupervisor), pending: nil}}

  @impl true
  def handle_call({:begin, device, opts}, {owner, _}, %{pending: nil} = state) do
    broker = self()
    id = Protocol.id()
    task = Task.Supervisor.async_nolink(state.supervisor, fn -> attempt(broker, id, opts) end)

    pending = %{
      id: id,
      owner: owner,
      device: device,
      monitor: Process.monitor(owner),
      task: task,
      stream: nil,
      cancelled: false
    }

    {:reply, {:ok, id}, %{state | pending: pending}}
  end

  def handle_call({:begin, _, _}, _, state), do: {:reply, {:error, :login_pending}, state}

  def handle_call(
        {:cancel, id, device},
        {owner, _},
        %{pending: %{id: id, device: device, owner: owner} = p} = state
      ),
      do: {:reply, :ok, %{state | pending: stop(p)}}

  def handle_call({:cancel, _, _}, _from, state), do: {:reply, {:error, :not_found}, state}

  @impl true
  def handle_info({:challenge, id, ref, data}, %{pending: %{id: id} = p} = state) do
    next = %{p | stream: ref}

    if p.cancelled do
      {:noreply, %{state | pending: stop(next)}}
    else
      send(p.owner, {:coding_login, id, {:challenge, data}})
      {:noreply, %{state | pending: next}}
    end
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
    send(p.owner, {:coding_login, p.id, result})
    {:noreply, %{state | pending: nil}}
  end

  defp attempt(broker, id, opts) do
    Process.flag(:sensitive, true)

    with {:ok, exe} <- Vendors.binary("codex", opts),
         {:ok, conn} <- CodexRPC.open(exe, Keyword.put(opts, :timeout_ms, session_ms())) do
      try do
        start_login(conn, broker, id, opts)
      after
        CodexRPC.close(conn)
      end
    end
  end

  # The wait for the owner to approve, beside every other reply of the
  # session: the login's start and its cancel, then the account read.
  defp session_ms, do: @lifetime + CodexRPC.session_ms(2, 1)

  defp start_login(conn, broker, id, opts) do
    with {:ok, response, next} <-
           CodexRPC.call(conn, 2, "account/login/start", %{type: "chatgptDeviceCode"}),
         {:ok, login, data} <- challenge(response) do
      send(broker, {:challenge, id, conn.stream.ref, data})
      await_login(next, login, opts)
    else
      # This CLI, or a policy it is set up with, has no such sign-in.
      {:error, :rpc_rejected} -> {:error, :login_unavailable}
      {:error, reason} -> {:error, reason}
    end
  end

  defp challenge(%{
         "type" => "chatgptDeviceCode",
         "verificationUrl" => @url,
         "loginId" => login,
         "userCode" => code
       })
       when is_binary(login) and byte_size(login) in 1..256 and is_binary(code) do
    if Regex.match?(~r/\A[A-Za-z0-9-]{4,32}\z/, code),
      do: {:ok, login, %{url: @url, code: code, expires_in_s: div(@lifetime, 1000)}},
      else: {:error, :invalid_challenge}
  end

  defp challenge(_other), do: {:error, :invalid_challenge}

  defp await_login(conn, login, opts) do
    complete = fn
      %{
        "method" => "account/login/completed",
        "params" => %{"loginId" => ^login, "success" => true}
      } ->
        {:done, :signed_in}

      %{"method" => "account/login/completed", "params" => %{"loginId" => ^login}} ->
        {:error, :login_failed}

      _ ->
        :skip
    end

    case CodexRPC.next(conn, complete, @lifetime) do
      {:ok, :signed_in, next} -> verify(next, opts)
      {:error, reason} when reason in @gone -> {:error, :login_failed}
      {:error, reason} -> cancel_native(conn, login, reason)
    end
  end

  # Code follows whatever account the CLI is signed in to, so the finished
  # sign-in names it only by its label, as a check does.
  defp verify(conn, opts) do
    case Host.codex(CodexRPC.call(conn, 4, "account/read", %{refreshToken: false}), opts) do
      %{ready: true} = verified -> {:ok, Map.delete(verified, :account_id)}
      %{state: error} -> {:error, error}
    end
  end

  defp cancel_native(conn, login, reason) do
    case CodexRPC.call(conn, 3, "account/login/cancel", %{loginId: login}) do
      {:ok, %{"status" => status}, _} when status in ["canceled", "notFound"] -> {:error, reason}
      _ -> {:error, :cancellation_unconfirmed}
    end
  end
end
