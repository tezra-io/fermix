defmodule FermixCore.Coding.Executor.Challenge do
  @moduledoc """
  One short-lived owner for a native device login across independent
  requests. No challenge reaches a session subscriber or receipt. The
  window, pairing, issuing computer and current grant must all match.
  """
  use GenServer, restart: :temporary
  alias FermixCore.Coding.Executor.Login
  alias FermixCore.Coding.Protocol

  @spec call(map(), map()) :: {:ok, map()} | {:error, term()}
  def call(scope, %{"type" => "coding_login_begin", "agent" => agent} = req) when is_map(scope) do
    if agent == "codex" and available?(scope.opts) do
      start(scope, req)
    else
      {:error, :host_sign_in_required}
    end
  end

  def call(scope, %{"type" => type, "login_id" => id} = req)
      when type in ~w(coding_login_status coding_login_cancel) do
    # A sign-in this window cannot use is not found from here: the answer
    # is about that one handle, never this device's Code access.
    case Registry.lookup(active(scope), {:login, id}) do
      [{pid, _}] -> GenServer.call(pid, {type, binding(scope, req)})
      [] -> {:error, :not_found}
    end
  catch
    :exit, {_, {GenServer, :call, _}} -> {:error, :not_found}
  end

  @spec surface(map(), keyword()) :: map()
  def surface(%{vendor: "codex", recovery: :device_code} = info, opts) when is_list(opts) do
    if available?(opts), do: info, else: %{info | recovery: :host}
  end

  def surface(%{recovery: :device_code} = info, _opts), do: %{info | recovery: :host}
  def surface(info, opts) when is_map(info) and is_list(opts), do: info

  @doc "An owner installation must qualify device login before offering renewal."
  @spec available?(keyword()) :: boolean()
  def available?(opts) when is_list(opts) do
    vendor = Keyword.get(opts, :vendor_opts, [])

    Keyword.get(opts, :device_login?, false) and
      Keyword.get(vendor, :deployment, :owner) == :owner
  end

  defp active(scope), do: Keyword.get(scope.opts, :active, FermixCore.Coding.Active)

  defp binding(scope, req),
    do:
      Protocol.digest(%{
        window: req["action_window"],
        scope: Map.take(scope, [:actor, :device, :executor_id, :home, :owner, :binding_revision])
      })

  defp start(scope, req) do
    id = Protocol.id()
    name = {:via, Registry, {active(scope), {:login, id}}}
    sup = Keyword.get(scope.opts, :sessions, FermixCore.Coding.Sessions)

    opts =
      Keyword.get(scope.opts, :vendor_opts, [])
      |> Keyword.put(:expected_account, req["account_id"])

    registry = Keyword.get(scope.opts, :registry, FermixCore.Coding.Registry)
    args = {name, id, scope.device, binding(scope, req), opts, registry}

    with {:ok, pid} <- DynamicSupervisor.start_child(sup, {__MODULE__, args}) do
      GenServer.call(pid, :ready, 15_000)
    end
  catch
    :exit, {_, {GenServer, :call, _}} -> {:error, :login_unavailable}
  end

  @spec start_link(tuple()) :: GenServer.on_start()
  def start_link({name, _, _, _, _, _} = args),
    do: GenServer.start_link(__MODULE__, args, name: name)

  @impl true
  def init({_, id, device, bound, opts, registry}) do
    Process.flag(:sensitive, true)
    {:ok, _} = Registry.register(registry, :clients, device)
    {:ok, _} = Registry.register(registry, :managed_turns, :login)
    Process.send_after(self(), :expired, 600_000)

    {:ok,
     %{id: id, device: device, binding: bound, opts: opts, native: nil, caller: nil, view: nil}}
  end

  @impl true
  def handle_call(:ready, from, s) do
    case Login.begin("codex", s.device, s.opts) do
      {:ok, ref} -> {:noreply, %{s | native: ref, caller: from}}
      {:error, why} -> {:stop, :normal, {:error, why}, s}
    end
  end

  def handle_call({"coding_login_status", bound}, _, %{binding: bound} = s),
    do: {:reply, s.view || {:error, :login_pending}, s}

  def handle_call({"coding_login_cancel", bound}, _, %{binding: bound} = s) do
    case Login.cancel(s.native, s.device, s.opts) do
      :ok -> {:stop, :normal, {:ok, %{cancelled: true}}, s}
      {:error, why} -> {:reply, {:error, why}, s}
    end
  end

  def handle_call(_, _, s), do: {:reply, {:error, :not_found}, s}

  @impl true
  def handle_info({:coding_login, id, {:challenge, data}}, %{native: id} = s) do
    GenServer.reply(s.caller, {:ok, %{login_id: s.id, revision: 1}})
    {:noreply, %{s | view: {:ok, Map.put(data, :state, :challenge)}, caller: nil}}
  end

  def handle_info({:coding_login, id, result}, %{native: id, caller: nil} = s) do
    Process.send_after(self(), :expired, 60_000)
    {:noreply, %{s | view: result}}
  end

  def handle_info({:coding_login, id, result}, %{native: id} = s) do
    GenServer.reply(s.caller, result)
    {:stop, :normal, s}
  end

  def handle_info(msg, s) when msg in [:expired, :coding_revoked, :revoked],
    do: {:stop, :normal, s}
end
