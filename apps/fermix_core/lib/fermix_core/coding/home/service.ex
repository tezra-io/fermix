defmodule FermixCore.Coding.Home.Service do
  @moduledoc """
  The home entry point for the first-party Code channel. Transport supplies
  the identity. Only the selected executor resolves file and vendor handles.
  No request on this path is a personal-agent message.
  """

  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Attachments
  alias FermixCore.Coding.Executor.Capacity
  alias FermixCore.Coding.Executor.Challenge
  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Home.Briefs
  alias FermixCore.Coding.Home.Cutover
  alias FermixCore.Coding.Home.Dictation
  alias FermixCore.Coding.Home.Follow
  alias FermixCore.Coding.Home.Projects
  alias FermixCore.Coding.Home.Requests
  alias FermixCore.Coding.Home.Route
  alias FermixCore.Coding.Home.Sync
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Telemetry
  alias FermixCore.Harness.Config
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Home.AlwaysOn
  alias FermixCore.Home.ComputerName
  alias FermixCore.Home.Epoch
  alias FermixCore.Memory.Repo
  alias FermixCore.Setup.ConfigStore

  @window_s 86_400
  @agents ~w(codex claude)
  # A Code line is at most 32 KiB; leave the envelope its room.
  @notice_budget 28_000

  # Picked out of the contract's request types (`Protocol.types/0`), which
  # `Protocol.subset!/1` checks as this module compiles: the requests that
  # change a session's place in the list, the ones that change which
  # folders, grants or projects the list shows, the ones whose rows the
  # home adds its own facts to, the ones the home answers itself, and the
  # project requests the home records. `Coding.RequestRoutesTest` holds
  # every contract type to one route and each list to its stated types.
  @index_changes Protocol.subset!(~w(coding_update coding_notify coding_forget))
  @refreshes Protocol.subset!(
               ~w(coding_grant coding_ungrant coding_acknowledge coding_rebind coding_project_attach
                  coding_project_detach coding_project_rename coding_project_remove)
             )
  @enriched Protocol.subset!(~w(coding_list coding_changes coding_open))
  @home_answers Protocol.subset!(
                  ~w(coding_inbox coding_events coding_notice coding_read coding_presented
                     coding_status coding_cancel)
                )
  @project_requests Protocol.subset!(
                      ~w(coding_grant coding_projects coding_project_create coding_project_rename
                         coding_project_attach coding_project_detach coding_project_remove)
                    )
  # The requests the home answers itself, from its own store or process:
  # every brief and dictation request, the project requests, the notices
  # and the saved default computer.
  @answered_here Enum.filter(
                   Protocol.types(),
                   &String.starts_with?(&1, ["coding_brief_", "coding_dictation_"])
                 ) ++
                   @project_requests ++
                   Protocol.subset!(
                     ~w(coding_inbox coding_events coding_notice coding_presented coding_read
                        coding_default)
                   )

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
         {:ok, home} <- Repo.coding(:home_id, server: repo),
         {:ok, name} <- name(opts) do
      local = local_executor(home, repo, opts)
      scope = new_scope(local, identity, repo, opts)
      hello(scope, name)
    end
  end

  def open(_identity, _opts), do: {:error, :not_authorized}

  @doc "Revalidate a persisted Code binding without a connection, sign-in probe or new consent."
  @spec resume(map(), keyword(), :home | :executor) :: {:ok, map()} | {:error, term()}
  def resume(binding, opts, origin \\ :executor)

  def resume(%{client: client, device: device, owner: "main"} = binding, opts, origin)
      when client in [:phone, :desktop] and is_binary(device) and is_list(opts) do
    repo = Keyword.get(opts, :repo, Repo)

    with :ok <- enabled(opts),
         {:ok, home} when home == binding.home <- Repo.coding(:home_id, server: repo),
         {:ok, epoch} when epoch == binding.epoch <- epoch(opts),
         opts = Keyword.put(opts, :epoch, epoch),
         local = local_executor(home, repo, opts),
         s = new_scope(local, binding, repo, opts),
         {:ok, target} <- restore(s, binding.executor_id, origin),
         true <-
           target.binding_revision == binding.binding_revision and
             target.generation == binding.generation,
         :ok <- authorized(target, "background") do
      {:ok, Map.put(target, :authorized?, fn -> permitted?(target) end)}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :stale_binding}
    end
  end

  defp epoch(opts) do
    case Keyword.fetch(opts, :epoch) do
      {:ok, epoch} -> {:ok, epoch}
      :error -> Epoch.read(ConfigStore.fermix_home())
    end
  end

  defp restore(%{local_id: id} = s, id, _origin), do: {:ok, s}

  defp restore(s, id, origin) do
    {routes, _, _} = Route.targets(s)
    Route.select(Map.put(s, :routes, routes), id, origin)
  end

  defp enabled(opts) do
    if Protocol.available?(opts), do: :ok, else: {:error, :disabled}
  end

  defp name(opts) do
    case Keyword.fetch(opts, :computer_name) do
      {:ok, name} when is_binary(name) -> {:ok, name}
      :error -> ComputerName.read()
    end
  end

  defp local_executor(home, repo, opts) do
    with {:ok, store} <- Repo.coding(:store, server: repo),
         {:ok, :open} <- MachineStore.operation(:activate_store, server: store),
         {:ok, %{home: ^home} = local} <-
           Cutover.ensure(server: repo, epoch: Keyword.get(opts, :epoch, 1)) do
      local
    else
      {:error, reason} -> %{home: home, executor_id: nil, local_error: reason}
      {:ok, _} -> %{home: home, executor_id: nil, local_error: :home_changed}
    end
  end

  defp local_offer(%{local_id: nil, local_error: reason}, name) do
    # A raw SQLite or filesystem reason can contain private host paths.
    safe =
      case reason do
        code
        when code in [
               :home_changed,
               :executor_changed,
               :missing_committed_ledger,
               :ledger_inventory_mismatch,
               :missing_ledger_marker,
               :invalid_epoch
             ] ->
          code

        _ ->
          :store_unavailable
      end

    {:ok, [], [%{name: name, reason: safe}]}
  end

  defp local_offer(scope, name) do
    with {:ok, continued} <- home(scope, {:device, scope}) do
      target = Map.put(offer(scope, name), :continued, continued)

      case Attachments.offer(scope.opts) do
        nil -> {:ok, [target], []}
        files -> {:ok, [Map.put(target, :attachments, files)], []}
      end
    end
  end

  defp new_scope(local, identity, repo, opts) do
    pairing = Map.get(identity, :pairing, Keyword.get(opts, :notice_pairing))
    principal = Map.take(identity, [:client, :device, :owner])

    actor =
      if is_binary(pairing),
        do: Protocol.digest(Map.put(principal, :pairing, pairing)),
        else: Protocol.digest(principal)

    Map.merge(local, %{
      client: identity.client,
      device: identity.device,
      pairing: pairing,
      owner: identity.owner,
      actor: actor,
      local_id: local.executor_id,
      epoch: Keyword.get(opts, :epoch, 1),
      repo: repo,
      opts: opts,
      window: Protocol.id(),
      # This connection's own, naming its tails.
      stream: Protocol.id(),
      expires_at: System.system_time(:second) + @window_s,
      generation: actor,
      binding_revision: Keyword.get(opts, :epoch, 1)
    })
  end

  defp hello(scope, name) do
    always_on = Keyword.get_lazy(scope.opts, :always_on?, &AlwaysOn.here?/0)

    with {:ok, preference} <- home(scope, {:preference, scope}),
         {:ok, local, errors} <- local_offer(scope, name) do
      {routes, linked, unavailable} = Route.targets(scope)
      scope = Map.put(scope, :routes, routes)

      view = %{
        coding_v: Protocol.version(),
        action_window: scope.window,
        expires_at: scope.expires_at,
        targets: local ++ Enum.reverse(linked),
        unavailable: errors ++ Enum.reverse(unavailable),
        preference: preference,
        dictation: Dictation.capability(scope.opts),
        default_agent: Config.default_vendor()
      }

      hello =
        if always_on and is_binary(scope.local_id),
          do: Map.put(view, :always_on_executor_id, scope.local_id),
          else: view

      {:ok, scope, hello}
    end
  end

  @spec offer(map(), String.t()) :: map()
  def offer(scope, name) when is_map(scope) and is_binary(name) do
    passive = Keyword.get(scope.opts, :passive, &Host.passive/2)

    agents =
      for vendor <- @agents do
        passive.(vendor, Keyword.get(scope.opts, :vendor_opts, []))
        |> Challenge.surface(scope.opts)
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
         {:ok, scope} <- Route.select(scope, request["executor_id"], authority(request["type"])),
         :ok <- target(scope, request),
         :ok <- authorized(scope, request["type"]),
         :ok <- Attachments.admit(scope, request) do
      Requests.once(scope, request, &perform(&1, request))
    end
  end

  # Continue itself authorizes this one activation. The durable grant is
  # published only after the chosen computer has acknowledged the binding.
  defp perform(s, %{"type" => "coding_continue"} = request) do
    token = Protocol.id()

    check = fn ->
      enabled(s.opts) == :ok and home(s, {:continuing, s, token}) == {:ok, true}
    end

    with {:ok, :pending} <- home(s, {:begin_continue, s, token}),
         {:ok, view} <- Route.call(Map.put(s, :authorized?, check), request),
         true <- view["continued"] == true,
         :ok <- enabled(s.opts),
         :ok <- validate_window(s, request),
         {:ok, current} <- Route.select(s, s.executor_id),
         :ok <- target(current, request),
         {:ok, :granted} <- home(current, {:grant_device, current, token}) do
      :ok = Activity.signal(s.opts, :code_follow, :reconcile)
      {:ok, view}
    else
      false -> {:error, :invalid_receipt}
      {:error, reason} -> {:error, reason}
    end
  end

  defp perform(s, request) do
    with {:ok, view} <- route(s, request) do
      :ok = announce(s, request["type"])
      {:ok, view}
    end
  end

  defp announce(s, type) when type in @index_changes,
    do: Activity.announce(s, {:coding_index, s.executor_id})

  defp announce(s, type) when type in @refreshes,
    do: Activity.announce(s, {:coding_refresh, s.executor_id})

  defp announce(_, _), do: :ok

  defp authority(type) when type in @home_answers, do: :home

  defp authority(_), do: :executor

  defp refresh_notices(%{peer: %{connected: false}}), do: {:ok, true}

  defp refresh_notices(s) do
    if Follow.following?(s), do: {:ok, false}, else: sync_now(s)
  end

  defp sync_now(s) do
    case Sync.pull(s) do
      {:ok, n} ->
        {:ok, n >= 100}

      {:error, why} = error ->
        if Protocol.uncertain?(why), do: {:ok, true}, else: error
    end
  end

  # Every answer has the wire shape. A computer's comes in it from
  # `Route.call/2`, whichever route it took, and the answers the home gives
  # itself take it here, so a repeated request's kept receipt reads as the
  # first answer did.
  defp route(scope, %{"type" => type} = request) when type in @answered_here do
    with {:ok, view} <- answer(scope, request), do: {:ok, Protocol.wire(view)}
  end

  defp route(scope, %{"type" => type} = request) when type in @enriched do
    with {:ok, view} <-
           Route.call(Map.put(scope, :authorized?, fn -> permitted?(scope) end), request) do
      enrich(scope, view)
    end
  end

  defp route(scope, request),
    do: Route.call(Map.put(scope, :authorized?, fn -> permitted?(scope) end), request)

  defp answer(scope, %{"type" => "coding_brief_" <> _} = req) do
    Briefs.call(Map.put(scope, :authorized?, fn -> permitted?(scope) end), req)
  end

  defp answer(scope, %{"type" => op} = req) when op in @project_requests do
    Projects.call(Map.put(scope, :authorized?, fn -> permitted?(scope) end), req)
  end

  defp answer(scope, %{"type" => "coding_dictation_" <> _} = req) do
    Dictation.call(
      Map.put(scope, :authorized?, fn -> permitted?(scope, scope.executor_id) end),
      req
    )
  end

  defp answer(scope, %{"type" => "coding_inbox"} = req) do
    op = {:inbox, scope, Map.get(req, "after_seq", 0), Map.get(req, "limit", 50)}

    with {:ok, delayed} <- refresh_notices(scope),
         {:ok, rows} <- home(scope, op),
         {:ok, rows} <- titled(scope, rows),
         {:ok, cursor} <- home(scope, {:head, scope}),
         {:ok, unread} <- home(scope, {:delivery, {:unread, scope}}),
         do: {:ok, %{notices: rows, notice_cursor: cursor, delayed: delayed, unread: unread}}
  end

  defp answer(scope, %{"type" => "coding_events"} = req) do
    with {:ok, page} <- home(scope, {:events, scope, req}),
         {:ok, changes} <- titled(scope, page.changes),
         do: {:ok, %{page | changes: changes}}
  end

  defp answer(scope, %{"type" => "coding_notice", "notice_id" => id}) do
    with {:ok, notice} <- home(scope, {:notice, scope, id}),
         {:ok, [named]} <- titled(scope, [notice]),
         do: {:ok, named}
  end

  defp answer(scope, %{"type" => "coding_presented", "notice_id" => id, "expected_rev" => rev}) do
    op = {:presented, scope, id, rev, System.system_time(:millisecond)}

    with {:ok, row} <- home(scope, {:delivery, op}),
         :ok <-
           Telemetry.notice(
             %{notice_id: id, revision: rev, executor_id: scope.executor_id},
             :presented
           ),
         do: {:ok, row}
  end

  defp answer(scope, %{"type" => "coding_read", "notice_id" => id, "expected_rev" => rev}) do
    with {:ok, row} <- home(scope, {:read, scope, id, rev}),
         :ok <-
           Telemetry.notice(
             %{notice_id: id, revision: rev, executor_id: scope.executor_id},
             :read
           ),
         :ok <- Sync.committed(scope),
         do: {:ok, row}
  end

  defp answer(scope, %{"type" => "coding_default", "expected_rev" => rev, "clear" => clear}),
    do: home(scope, {:default, scope, rev, clear})

  defp enrich(s, %{"rows" => rows} = page) do
    with {:ok, enriched} <- combine(s, rows), do: {:ok, %{page | "rows" => enriched}}
  end

  defp enrich(s, view) do
    with {:ok, [row]} <- combine(s, [view]), do: {:ok, row}
  end

  defp combine(_, []), do: {:ok, []}

  defp combine(s, rows) when is_list(rows) and length(rows) <= 50 do
    pairs = for r <- rows, do: [r["task_id"], r["project_id"]]

    with {:ok, info} <- home(s, {:row_info, s, pairs}) do
      {:ok, Enum.map(rows, &merge_row(&1, info))}
    end
  end

  # The home's own facts about a row join it under their wire names.
  defp merge_row(%{"task_id" => id} = row, info) do
    Enum.reduce(Map.fetch!(info, id), row, fn {key, value}, acc ->
      Map.put(acc, Atom.to_string(key), value)
    end)
  end

  # A notice names its session only when that session is this computer's
  # own and its list would show it. A linked computer's titles never come
  # to the home. Titles fill the page in order while it fits its budget.
  defp titled(_s, []), do: {:ok, []}

  defp titled(%{local_id: id, executor_id: id, store: store} = s, notices)
       when is_binary(id) and not is_map_key(s, :peer) do
    ids = notices |> Enum.map(& &1.task_id) |> Enum.uniq()

    with {:ok, titles} <- MachineStore.operation({:catalog, {:titles, s, ids}}, server: store) do
      base = byte_size(Jason.encode!(notices))
      {named, _} = Enum.map_reduce(notices, base, &name_notice(&1, titles[&1.task_id], &2))
      {:ok, named}
    end
  end

  defp titled(_s, notices), do: {:ok, notices}

  defp name_notice(notice, nil, bytes), do: {notice, bytes}

  defp name_notice(notice, title, bytes) do
    # `{"title":…}` is one byte longer than the `,"title":…` it adds.
    total = bytes + byte_size(Jason.encode!(%{title: title})) - 1

    if total <= @notice_budget,
      do: {Map.put(notice, :title, title), total},
      else: {notice, bytes}
  end

  @doc "Withdraw the pairing at its home. The trust store has already removed the device."
  @spec revoke(String.t(), keyword()) :: :ok
  def revoke(device, opts \\ []) when is_binary(device) and device != "" and is_list(opts) do
    :ok = Repo.revoke_coding_device(Keyword.get(opts, :repo, Repo), device)
    disconnect(Keyword.get(opts, :registry, FermixCore.Coding.Registry), device)
  end

  @doc "Disabling the feature also stops managed turns while session discovery is unavailable."
  @spec disable(keyword()) :: :ok
  def disable(opts \\ []) when is_list(opts) do
    registry = Keyword.get(opts, :registry, FermixCore.Coding.Registry)
    :ok = disconnect(registry, :all)
    :ok = Live.revoke(registry, :all)
    GenServer.cast(Keyword.get(opts, :index, Index), :disabled)
  end

  defp disconnect(registry, device) do
    if registry && Process.whereis(registry) do
      Registry.dispatch(registry, :clients, &close_clients(&1, device))
    end

    :ok
  end

  defp close_clients(entries, device) do
    for {pid, id} <- entries, device == :all or device == id, do: send(pid, :coding_revoked)
  end

  @spec permitted?(map()) :: boolean()
  def permitted?(%{opts: opts} = s),
    do: enabled(opts) == :ok and home(s, {:device, s}) == {:ok, true}

  @spec permitted?(map(), String.t(), String.t()) :: boolean()
  def permitted?(scope, id, op) when is_map(scope) and is_binary(id) and is_binary(op) do
    case Route.select(scope, id, authority(op)) do
      {:ok, target} -> permitted?(target)
      {:error, _} -> false
    end
  end

  @spec permitted?(map(), String.t()) :: boolean()
  def permitted?(scope, id) when is_map(scope) and is_binary(id) do
    case Route.select(scope, id) do
      {:ok, target} -> permitted?(target)
      {:error, _} -> false
    end
  end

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

  defp authorized(_scope, "coding_continue"), do: :ok

  defp authorized(scope, _type) do
    case home(scope, {:device, scope}) do
      {:ok, true} -> :ok
      {:ok, false} -> {:error, :continue_required}
      {:error, reason} -> {:error, reason}
    end
  end

  defp home(scope, operation), do: Repo.coding(operation, server: scope.repo)
end
