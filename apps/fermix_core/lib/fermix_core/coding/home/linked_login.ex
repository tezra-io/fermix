defmodule FermixCore.Coding.Home.LinkedLogin do
  @moduledoc """
  A sign-in a device of this home began on a linked computer. That computer
  knows the home and none of its devices, so when the device's access ends
  this process cancels the code there. It lives as long as the code can.
  """
  use GenServer, restart: :temporary
  require Logger
  alias FermixCore.Coding.Home.Route
  alias FermixCore.Coding.Protocol

  @lifetime_ms 600_000

  @doc """
  Follow the sign-in `id` that `begin` started on the scope's linked computer,
  or took up again there: the window it was taken up in is the one that can
  cancel it, so the process that knew the window before is done.
  """
  @spec watch(map(), map(), String.t()) :: :ok | {:error, term()}
  def watch(%{peer: _, authorized?: check} = scope, %{"agent" => _} = begin, id)
      when is_function(check, 0) and is_binary(id) do
    cancel = %{
      "type" => "coding_login_cancel",
      "request_id" => Protocol.id(),
      "expected_rev" => 1,
      "login_id" => id
    }

    request = begin |> Map.drop(~w(agent method)) |> Map.merge(cancel)
    sup = Keyword.get(scope.opts, :sessions, FermixCore.Coding.Sessions)

    with {:ok, pid} <- DynamicSupervisor.start_child(sup, {__MODULE__, {scope, request}}) do
      earlier = Registry.lookup(registry(scope), {:linked_login, id})
      for {old, _} <- earlier, old != pid, do: send(old, :over)
      :ok
    end
  end

  @spec start_link({map(), map()}) :: GenServer.on_start()
  def start_link({scope, request}) when is_map(scope) and is_map(request),
    do: GenServer.start_link(__MODULE__, {scope, request})

  @impl true
  def init({scope, request} = state) do
    {:ok, _} = Registry.register(registry(scope), :clients, scope.device)
    {:ok, _} = Registry.register(registry(scope), {:linked_login, request["login_id"]}, nil)
    Process.send_after(self(), :over, @lifetime_ms)
    {:ok, state, {:continue, :check}}
  end

  # Access that ended while that computer answered told no one here.
  @impl true
  def handle_continue(:check, {scope, _request} = state) do
    if scope.authorized?.(), do: {:noreply, state}, else: withdraw(state)
  end

  @impl true
  def handle_info(:coding_revoked, state), do: withdraw(state)
  def handle_info(:over, state), do: {:stop, :normal, state}

  defp registry(scope), do: Keyword.get(scope.opts, :registry, FermixCore.Coding.Registry)

  # A sign-in that is over by now is not found there.
  defp withdraw({scope, request} = state) do
    case Route.call(scope, request) do
      {:ok, _} ->
        :ok

      {:error, {:linked, "not_found"}} ->
        :ok

      {:error, reason} ->
        Logger.warning("A linked computer did not cancel a sign-in: #{inspect(reason)}")
    end

    {:stop, :normal, state}
  end
end
