defmodule FermixCore.Coding.Service do
  @moduledoc """
  The home entry point for the first-party Code channel. Transport supplies
  the identity. Only the selected executor resolves file and vendor handles.
  No request on this path is a personal-agent message.
  """

  alias FermixCore.Coding.Capacity
  alias FermixCore.Coding.Cutover
  alias FermixCore.Coding.Executor
  alias FermixCore.Coding.Host
  alias FermixCore.Coding.Native
  alias FermixCore.Coding.Protocol
  alias FermixCore.Harness.Config
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Home.AlwaysOn
  alias FermixCore.Home.ComputerName
  alias FermixCore.Memory.Repo

  @window_s 86_400
  @agents ~w(codex claude)

  @spec open(map(), keyword()) :: {:ok, map(), map()} | {:error, term()}
  def open(identity, opts \\ [])

  def open(
        %{role: :primary, caller: :independent, client: client, device: device, owner: "main"} =
          identity,
        opts
      )
      when client in [:phone, :desktop] and is_binary(device) and byte_size(device) in 1..128 and
             is_list(opts) do
    repo = Keyword.get(opts, :repo, Repo)

    with :ok <- enabled(opts),
         {:ok, store} <- Repo.coding(:store, server: repo),
         {:ok, :open} <- MachineStore.operation(:activate_store, server: store),
         {:ok, local} <- Cutover.ensure(server: repo),
         {:ok, name} <- name(opts) do
      scope = new_scope(local, identity, repo, opts)
      hello(scope, name)
    end
  end

  def open(_identity, _opts), do: {:error, :not_authorized}

  defp enabled(opts) do
    if Keyword.get(opts, :enabled?, &Config.enabled?/0).(), do: :ok, else: {:error, :disabled}
  end

  defp name(opts) do
    case Keyword.fetch(opts, :computer_name) do
      {:ok, name} when is_binary(name) -> {:ok, name}
      :error -> ComputerName.read()
    end
  end

  defp new_scope(local, identity, repo, opts) do
    actor = Protocol.digest(Map.take(identity, [:client, :device, :owner]))

    Map.merge(local, %{
      client: identity.client,
      device: identity.device,
      owner: identity.owner,
      actor: actor,
      local_id: local.executor_id,
      repo: repo,
      opts: opts,
      window: Native.id(),
      expires_at: System.system_time(:second) + @window_s,
      generation: actor,
      binding_revision: Keyword.get(opts, :epoch, 1)
    })
  end

  defp hello(scope, name) do
    always_on = Keyword.get_lazy(scope.opts, :always_on?, &AlwaysOn.here?/0)

    with {:ok, continued} <- home(scope, {:device, scope}) do
      target = Map.merge(offer(scope, name), %{continued: continued})

      view = %{
        coding_v: Protocol.version(),
        action_window: scope.window,
        expires_at: scope.expires_at,
        targets: [target],
        default_agent: Config.default_vendor()
      }

      hello = if always_on, do: Map.put(view, :always_on_executor_id, scope.local_id), else: view
      {:ok, scope, hello}
    end
  end

  @spec offer(map(), String.t()) :: map()
  def offer(scope, name) when is_map(scope) and is_binary(name) do
    passive = Keyword.get(scope.opts, :passive, &Host.passive/2)

    agents =
      for vendor <- @agents do
        passive.(vendor, Keyword.get(scope.opts, :vendor_opts, []))
        |> Map.take([:vendor, :state, :ready, :recovery])
      end

    facts = Capacity.facts(Keyword.get_lazy(scope.opts, :total_memory_bytes, &Capacity.total/0))

    Map.merge(facts, %{
      executor_id: scope.executor_id,
      binding_revision: scope.binding_revision,
      name: name,
      online: true,
      agents: agents
    })
  end

  @doc "Authorization and revision are checked again on every operation, including continued reads."
  @spec call(map(), map()) :: {:ok, map()} | {:error, term()}
  def call(%{opts: opts} = scope, request) when is_map(request) do
    with :ok <- enabled(opts),
         :ok <- Protocol.validate(request),
         :ok <- validate_window(scope, request),
         :ok <- target(scope, request),
         :ok <- authorized(scope, request["type"]) do
      Executor.call(Map.put(scope, :authorized?, fn -> permitted?(scope) end), request)
    end
  end

  @spec revoke(map()) :: :ok | {:error, term()}
  def revoke(%{repo: _} = scope) do
    with {:ok, :revoked} <- home(scope, {:revoke_device, scope}), do: :ok
  end

  @spec permitted?(map()) :: boolean()
  def permitted?(%{opts: opts} = s),
    do: enabled(opts) == :ok and home(s, {:device, s}) == {:ok, true}

  defp validate_window(scope, %{"action_window" => window}) do
    if window == scope.window and System.system_time(:second) < scope.expires_at,
      do: :ok,
      else: {:error, :expired_action}
  end

  defp validate_window(_scope, _request), do: :ok

  defp target(scope, request) do
    cond do
      request["executor_id"] != scope.executor_id -> {:error, :wrong_executor}
      request["binding_revision"] != scope.binding_revision -> {:error, :stale_binding}
      true -> :ok
    end
  end

  defp authorized(scope, "coding_continue") do
    with {:ok, :granted} <- home(scope, {:grant_device, scope}), do: :ok
  end

  defp authorized(scope, _type) do
    case home(scope, {:device, scope}) do
      {:ok, true} -> :ok
      {:ok, false} -> {:error, :continue_required}
      {:error, reason} -> {:error, reason}
    end
  end

  defp home(scope, operation), do: Repo.coding(operation, server: scope.repo)
end
