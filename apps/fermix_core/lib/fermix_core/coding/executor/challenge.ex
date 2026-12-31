defmodule FermixCore.Coding.Executor.Challenge do
  @moduledoc """
  One short-lived owner for a native sign-in across independent
  requests. No challenge reaches a session subscriber or receipt. The
  window, pairing, issuing computer and current grant must all match.

  The owner leaves the app for the vendor's page, which can end the app's
  connection, and the code waits on. A device that asks again meanwhile, in
  whatever window it has by then, takes that same challenge up, or the
  sign-in it ended in where the device has not been told of it. One that waits
  for a code is never taken up as one in the browser, nor the other way round.
  """
  use GenServer, restart: :temporary
  alias FermixCore.Coding.Executor.Login
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Protocol

  @lifetime_ms 600_000
  # How long the CLI may take to give a code, and to let go of one: its own
  # waits for each reply and its close (`CodexRPC`), and its start.
  @begin_ms 25_000
  @cancel_ms 20_000

  @spec call(map(), map()) :: {:ok, map()} | {:error, term()}
  def call(scope, %{"type" => "coding_login_begin", "agent" => agent} = req) when is_map(scope) do
    if Harnesses.can?(agent, :login) and available?(scope.opts) do
      with :none <- again(scope, req), do: start(scope, req)
    else
      {:error, :host_sign_in_required}
    end
  end

  def call(scope, %{"type" => type, "login_id" => id} = req)
      when type in ~w(coding_login_status coding_login_cancel coding_login_callback) do
    # A sign-in this window cannot use is not found from here: the answer
    # is about that one handle, never this device's Code access.
    case Registry.lookup(active(scope), {:login, id}) do
      [{pid, _}] -> GenServer.call(pid, asked(type, binding(scope, req), req), @cancel_ms)
      [] -> {:error, :not_found}
    end
  catch
    :exit, {:timeout, {GenServer, :call, _}} -> {:error, :cancellation_unconfirmed}
    :exit, {_, {GenServer, :call, _}} -> {:error, :not_found}
  end

  defp asked("coding_login_callback" = type, bound, %{"query" => query}), do: {type, bound, query}
  defp asked(type, bound, _req), do: {type, bound}

  @doc "`info` as an app is told it: a sign-in it could not start is not offered."
  @spec surface(map(), keyword()) :: map()
  def surface(%{vendor: vendor, recovery: :device_code} = info, opts) when is_list(opts) do
    if Harnesses.can?(vendor, :login) and available?(opts),
      do: info,
      else: %{info | recovery: :host}
  end

  def surface(info, opts) when is_map(info) and is_list(opts), do: info

  @doc "A computer the owner runs offers the device login; a managed service never does."
  @spec available?(keyword()) :: boolean()
  def available?(opts) when is_list(opts) do
    vendor = Keyword.get(opts, :vendor_opts, [])
    Keyword.get(vendor, :deployment, :owner) == :owner
  end

  defp active(scope), do: Keyword.get(scope.opts, :active, FermixCore.Coding.Active)

  defp binding(scope, req),
    do: Protocol.digest(%{window: req["action_window"], scope: holder(scope)})

  # The device an attempt belongs to, in whatever window it asks from.
  defp holder(scope),
    do: Map.take(scope, [:actor, :device, :executor_id, :home, :owner, :binding_revision])

  defp attempt(scope, req), do: {:signing_in, req["agent"], holder(scope)}

  # This device's own attempt, moved to the window it asks from now, or none:
  # one that is over makes way for a new one.
  defp again(scope, req) do
    case Registry.lookup(active(scope), attempt(scope, req)) do
      [{pid, _}] -> GenServer.call(pid, {:again, binding(scope, req), method(req)})
      [] -> :none
    end
  catch
    :exit, {_, {GenServer, :call, _}} -> :none
  end

  defp method(%{"method" => "browser"}), do: :browser
  defp method(_req), do: :device_code

  defp start(scope, req) do
    id = Protocol.id()
    name = {:via, Registry, {active(scope), {:login, id}}}
    sup = Keyword.get(scope.opts, :sessions, FermixCore.Coding.Sessions)

    opts = scope.opts |> Keyword.get(:vendor_opts, []) |> Keyword.put(:method, method(req))
    registry = Keyword.get(scope.opts, :registry, FermixCore.Coding.Registry)
    place = {active(scope), attempt(scope, req)}
    args = {name, id, req["agent"], scope.device, binding(scope, req), opts, registry, place}

    with {:ok, pid} <- DynamicSupervisor.start_child(sup, {__MODULE__, args}),
         do: ready(pid, sup, Keyword.get(scope.opts, :login_wait_ms, @begin_ms))
  end

  # A CLI that gave no code in time ends with the attempt.
  defp ready(pid, sup, wait) do
    GenServer.call(pid, :ready, wait)
  catch
    :exit, {_, {GenServer, :call, _}} ->
      true = DynamicSupervisor.terminate_child(sup, pid) in [:ok, {:error, :not_found}]
      {:error, :login_failed}
  end

  @spec start_link(tuple()) :: GenServer.on_start()
  def start_link({name, _, _, _, _, _, _, _} = args),
    do: GenServer.start_link(__MODULE__, args, name: name)

  @impl true
  def init({_, id, agent, device, bound, opts, registry, place}) do
    Process.flag(:sensitive, true)
    {:ok, _} = Registry.register(registry, :clients, device)
    {:ok, _} = Registry.register(registry, :managed_turns, :login)
    Process.send_after(self(), :expired, @lifetime_ms)
    until = now() + @lifetime_ms
    begun = %{id: id, agent: agent, device: device, binding: bound, opts: opts}
    none = %{native: nil, server: nil, caller: nil, view: nil, told: false, leaving: nil}
    {:ok, begun |> Map.merge(%{place: place, until: until}) |> Map.merge(none)}
  end

  @impl true
  def handle_call(:ready, from, %{place: {active, holder}} = s) do
    with {:ok, _} <- Registry.register(active, holder, nil),
         {:ok, ref} <- Login.begin(s.agent, s.device, s.opts) do
      {:noreply, %{s | native: ref, caller: from, server: Login.monitor(s.opts)}}
    else
      {:error, {:already_registered, _}} -> {:stop, :normal, {:error, :login_pending}, s}
      {:error, why} -> {:stop, :normal, {:error, why}, s}
    end
  end

  def handle_call({:again, _, _}, _, %{view: nil} = s),
    do: {:reply, {:error, :login_pending}, s}

  def handle_call({:again, _, _}, _, %{leaving: from} = s) when from != nil,
    do: {:reply, {:error, :login_pending}, s}

  def handle_call({:again, bound, method}, _, %{view: {:ok, view}, told: false} = s) do
    if view.state == :challenge and s.opts[:method] != method,
      do: {:reply, {:error, :login_pending}, s},
      else: {:reply, {:ok, begun(s)}, %{s | binding: bound}}
  end

  # One that failed, or whose end the device knows, makes way for the next.
  def handle_call({:again, _, _}, _, s) do
    :ok = free(s)
    {:stop, :normal, :none, s}
  end

  def handle_call({"coding_login_status", bound}, _, %{binding: bound, leaving: nil} = s),
    do: {:reply, shown(s), %{s | told: not waiting?(s)}}

  def handle_call({"coding_login_callback", bound, query}, _, %{binding: bound, leaving: nil} = s) do
    case Login.callback(s.native, s.device, query, s.opts) do
      :ok -> {:reply, {:ok, %{received: true}}, s}
      {:error, why} -> {:reply, {:error, why}, s}
    end
  end

  # Answered as the CLI lets go of the code: until then it takes no other.
  def handle_call({"coding_login_cancel", bound}, from, %{binding: bound, leaving: nil} = s) do
    case Login.cancel(s.native, s.device, s.opts) do
      :ok -> {:noreply, %{s | leaving: from}}
      {:error, why} -> {:reply, {:error, why}, s}
    end
  end

  def handle_call(_, _, s), do: {:reply, {:error, :not_found}, s}

  @impl true
  def handle_info({:coding_login, id, {:challenge, data}}, %{native: id} = s) do
    GenServer.reply(s.caller, {:ok, begun(s)})
    {:noreply, %{s | view: {:ok, Map.put(data, :state, :challenge)}, caller: nil}}
  end

  def handle_info({:coding_login, id, result}, %{native: id, leaving: from} = s)
      when from != nil do
    :ok = free(s)
    GenServer.reply(from, left(result))
    {:stop, :normal, s}
  end

  def handle_info({:coding_login, id, result}, %{native: id, caller: nil} = s),
    do: {:noreply, %{s | view: result}}

  def handle_info({:coding_login, id, result}, %{native: id} = s) do
    GenServer.reply(s.caller, result)
    {:stop, :normal, s}
  end

  # The attempt went with the process that held it, unless it had ended.
  def handle_info({:DOWN, ref, :process, _, _}, %{server: ref} = s) do
    if waiting?(s),
      do: handle_info({:coding_login, s.native, {:error, :login_failed}}, s),
      else: {:noreply, s}
  end

  def handle_info(msg, s) when msg in [:expired, :coding_revoked, :revoked, :engine_stopping],
    do: {:stop, :normal, s}

  # A crash report shows no code.
  @impl true
  def format_status(status) when is_map(status),
    do: status |> Map.replace(:state, :private) |> Map.replace(:message, :private)

  # Its place is free before the device hears of the end, and asks again.
  defp free(%{place: {active, holder}}), do: Registry.unregister(active, holder)

  # A sign-in that ended by itself as its cancel arrived, such as one the
  # owner finished, is no longer there to cancel.
  defp left({:error, :cancelled}), do: {:ok, %{cancelled: true}}
  defp left({:error, :cancellation_unconfirmed} = result), do: result
  defp left(_result), do: {:error, :not_found}

  defp begun(s), do: %{login_id: s.id, revision: 1}

  defp waiting?(%{view: nil}), do: true
  defp waiting?(%{view: view}), do: match?({:ok, %{state: :challenge}}, view)

  defp shown(%{view: nil}), do: {:error, :login_pending}

  # What is left of the code's life, however late it is read.
  defp shown(%{view: {:ok, %{state: :challenge} = data}} = s),
    do: {:ok, %{data | expires_in_s: max(div(s.until - now(), 1000), 1)}}

  defp shown(%{view: view}), do: view

  defp now, do: System.monotonic_time(:millisecond)
end
