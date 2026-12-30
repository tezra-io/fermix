defmodule FermixCore.Coding.Executor.Login do
  @moduledoc """
  One native sign-in attempt on this computer's Codex profile: with a code
  the owner enters on the vendor's page, or in the owner's browser.
  Only the initiating device connection sees the vendor challenge. Neither
  the vendor login ID nor a credential can be retrieved from a status page.
  The end of the process that began it withdraws the attempt, never an active
  coding turn.

  A browser sign-in ends at an address on this computer, where Codex waits for
  it. A browser on another computer cannot reach that, so the app there hands
  its answer to `callback/4`, which passes it on to Codex. PKCE keeps the
  answer useless to anyone else: only the Codex that began can redeem it.
  """

  use GenServer
  alias FermixCore.Coding.Executor.CodexRPC
  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.Vendors
  alias FermixCore.Net.HttpClient
  require Logger

  @url "https://auth.openai.com/codex/device"
  @start %{
    device_code: %{type: "chatgptDeviceCode"},
    browser: %{type: "chatgpt"}
  }
  # OpenAI sends the browser to one of the two ports Codex registered with it.
  @authorize %URI{scheme: "https", host: "auth.openai.com", port: 443, path: "/oauth/authorize"}
  @back ~r/\Ahttp:\/\/(127\.0\.0\.1|localhost):(1455|1457)\/auth\/callback\z/
  @last ~r/\Ahttp:\/\/(127\.0\.0\.1|localhost):\d+\/success(\?|\z)/
  @lifetime 10 * 60_000
  # The CLI ended by itself, so its code went with it and none is to cancel.
  @gone [:cli_exited, :worker_lost]

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Start a sign-in, by `:method`: a `:device_code`, unless told, or the `:browser`."
  @spec begin(String.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, atom()}
  def begin(vendor, device, opts \\ [])

  def begin("claude", device, opts) when is_binary(device) and is_list(opts),
    do: {:error, :host_sign_in_required}

  def begin("codex", device, opts)
      when is_binary(device) and byte_size(device) > 0 and is_list(opts) do
    if Keyword.get(opts, :deployment, :owner) == :owner,
      do: ask(opts, {:begin, device, opts}),
      else: {:error, :not_permitted}
  end

  @spec cancel(String.t(), String.t(), keyword()) :: :ok | {:error, atom()}
  def cancel(id, device, opts \\ []) when is_binary(id) and is_binary(device) and is_list(opts),
    do: ask(opts, {:cancel, id, device})

  @doc """
  The answer the owner's browser was sent back with, as its raw query. One that
  answers another sign-in is refused and this one waits on. The first that
  answers this one goes to Codex, whose own word then ends the attempt.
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
      back: nil,
      http: Keyword.get(opts, :req_options, []),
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

  def handle_call(
        {:callback, id, device, query},
        {owner, _},
        %{pending: %{id: id, device: device, owner: owner, cancelled: false, back: back} = p} =
          state
      )
      when back != nil do
    case hand_over(state.supervisor, p, back, query) do
      :ok -> {:reply, :ok, %{state | pending: %{p | back: :answered}}}
      {:error, why} -> {:reply, {:error, why}, state}
    end
  end

  def handle_call({:callback, _, _, _}, _from, state), do: {:reply, {:error, :not_found}, state}

  # A crash report shows neither the browser's answer nor what it must match.
  @impl true
  def format_status(status) when is_map(status),
    do: status |> Map.replace(:state, :private) |> Map.replace(:message, :private)

  @impl true
  def handle_info({:challenge, id, ref, data, back}, %{pending: %{id: id} = p} = state) do
    next = %{p | stream: ref, back: back}

    if p.cancelled do
      {:noreply, %{state | pending: stop(next)}}
    else
      send(p.owner, {:coding_login, id, {:challenge, data}})
      {:noreply, %{state | pending: next}}
    end
  end

  # The browser has been answered, so no other answer will come.
  def handle_info({:undelivered, id, why}, %{pending: %{id: id, cancelled: false} = p} = state) do
    Logger.warning("Codex took no answer to its browser sign-in: #{why}")
    {:noreply, %{state | pending: %{stop(p) | back: :lost}}}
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

  defp ended(%{back: :lost}, {:error, _}), do: {:error, :login_failed}
  defp ended(_pending, result), do: result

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
    method = Keyword.get(opts, :method, :device_code)

    with {:ok, response, next} <-
           CodexRPC.call(conn, 2, "account/login/start", Map.fetch!(@start, method)),
         {:ok, login, data, back} <- challenge(method, response) do
      send(broker, {:challenge, id, conn.stream.ref, data, back})
      await_login(next, login, opts)
    else
      # This CLI, or a policy it is set up with, has no such sign-in.
      {:error, :rpc_rejected} -> {:error, :login_unavailable}
      {:error, reason} -> {:error, reason}
    end
  end

  defp challenge(:device_code, %{
         "type" => "chatgptDeviceCode",
         "verificationUrl" => @url,
         "loginId" => login,
         "userCode" => code
       })
       when is_binary(login) and byte_size(login) in 1..256 and is_binary(code) do
    if Regex.match?(~r/\A[A-Za-z0-9-]{4,32}\z/, code),
      do: {:ok, login, %{url: @url, code: code, expires_in_s: div(@lifetime, 1000)}, nil},
      else: {:error, :invalid_challenge}
  end

  defp challenge(:browser, %{"type" => "chatgpt", "authUrl" => url, "loginId" => login})
       when is_binary(login) and byte_size(login) in 1..256 and is_binary(url) and
              byte_size(url) <= 4096 do
    with {:ok, %URI{query: query} = page} when is_binary(query) <- URI.new(url),
         @authorize <- %{page | query: nil},
         %{"redirect_uri" => back, "state" => state} when byte_size(state) >= 16 <-
           URI.decode_query(query),
         [_, _host, port] <- Regex.run(@back, back) do
      data = %{method: :browser, url: url, expires_in_s: div(@lifetime, 1000)}
      {:ok, login, data, %{port: port, state: state}}
    else
      _ -> {:error, :invalid_challenge}
    end
  end

  defp challenge(_method, _other), do: {:error, :invalid_challenge}

  # OpenAI may add to the value it was given, never change it.
  defp hand_over(_supervisor, _pending, :answered, _query), do: :ok

  defp hand_over(supervisor, %{id: id, http: http}, %{port: port, state: state}, query) do
    if query |> URI.decode_query() |> Map.get("state", "") |> String.starts_with?(state) do
      broker = self()
      work = fn -> deliver(broker, id, http, "http://127.0.0.1:#{port}", query) end
      {:ok, _} = Task.Supervisor.start_child(supervisor, work)
      :ok
    else
      {:error, :login_mismatch}
    end
  end

  # What Codex makes of an answer it took, it says itself. It waits on after
  # one it did not, which this attempt then ends.
  defp deliver(broker, id, http, origin, query) do
    Process.flag(:sensitive, true)

    with {:error, why} <- pass_on(http, origin, query),
         do: send(broker, {:undelivered, id, why})
  end

  # A last page of Codex's own ends a sign-in that worked, once it is asked
  # for. One that failed (200), or whose browser is sent on to a page of
  # OpenAI's, has ended by then.
  defp pass_on(http, origin, query) do
    with {:ok, %{status: 302} = sent_on} <- visit(http, origin <> "/auth/callback?" <> query),
         to = Req.Response.get_header(sent_on, "location"),
         true <- Enum.any?(to, &Regex.match?(@last, &1)),
         {:ok, %{status: 200}} <- visit(http, origin <> "/success") do
      :ok
    else
      false -> :ok
      {:ok, %{status: 200}} -> :ok
      {:ok, %{status: status}} -> {:error, "HTTP #{status}"}
      {:error, {sent, _exception}} -> {:error, sent}
    end
  end

  # Codex trades the answer for its account with OpenAI before it replies, and
  # ends the wait with the attempt.
  defp visit(http, url) do
    [url: url, headers: [connection: "close"], receive_timeout: @lifetime, decode_body: false]
    |> Keyword.merge(http)
    |> Req.new()
    |> HttpClient.request_once("Codex sign-in")
  end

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
