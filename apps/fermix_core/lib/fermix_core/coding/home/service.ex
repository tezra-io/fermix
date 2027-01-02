defmodule FermixCore.Coding.Home.Service do
  @moduledoc """
  The home entry point for the first-party Code channel. Transport supplies
  the identity. Only the selected executor resolves file and vendor handles.
  No request on this path is a personal-agent message.
  """

  require Logger

  import FermixCore.Coding.Protocol, only: [is_run: 1]

  alias FermixCore.Coding.Executor.Activity
  alias FermixCore.Coding.Executor.Attachments
  alias FermixCore.Coding.Executor.Capacity
  alias FermixCore.Coding.Executor.Challenge
  alias FermixCore.Coding.Executor.Host
  alias FermixCore.Coding.Executor.Index
  alias FermixCore.Coding.Executor.Live
  alias FermixCore.Coding.Harnesses
  alias FermixCore.Coding.Home.AppHarnesses
  alias FermixCore.Coding.Home.Cutover
  alias FermixCore.Coding.Home.Dictation
  alias FermixCore.Coding.Home.Follow
  alias FermixCore.Coding.Home.LinkedLogin
  alias FermixCore.Coding.Home.Projects
  alias FermixCore.Coding.Home.Requests
  alias FermixCore.Coding.Home.Route
  alias FermixCore.Coding.Home.Sync
  alias FermixCore.Coding.Protocol
  alias FermixCore.Coding.Telemetry
  alias FermixCore.Computers.Capabilities.Coding
  alias FermixCore.Harness.MachineStore
  alias FermixCore.Home.AlwaysOn
  alias FermixCore.Home.ComputerName
  alias FermixCore.Home.Epoch
  alias FermixCore.Memory.Repo
  alias FermixCore.Setup.ConfigStore

  @window_s 86_400

  # Picked out of the contract's request types (`Protocol.types/0`), which
  # `Protocol.subset!/1` checks as this module compiles: the requests that
  # change a session's place in the list, the ones that change which
  # folders, grants or projects the list shows, the ones that change what a
  # hello says of a computer, the ones whose reply an app follows the list
  # from, the ones the home answers itself, the project requests
  # the home records, and the ones that change which projects keep recaps on
  # a computer, which it is told at once. `Coding.RequestRoutesTest` holds
  # every contract type to one route and each list to its stated types.
  @index_changes Protocol.subset!(~w(coding_update coding_notify coding_forget))
  @refreshes Protocol.subset!(
               ~w(coding_grant coding_ungrant coding_acknowledge coding_project_create
                  coding_project_attach coding_project_detach coding_project_rename
                  coding_project_remove coding_project_recaps)
             )
  @offering Protocol.subset!(~w(coding_check coding_refresh coding_login_status coding_grant
                 coding_project_create coding_project_rename coding_project_attach
                 coding_project_detach coding_project_remove coding_project_recaps))
  @followed Protocol.subset!(~w(coding_list coding_changes))
  @home_answers Protocol.subset!(
                  ~w(coding_inbox coding_notice coding_read coding_presented coding_status
                     coding_cancel coding_project_recaps)
                )
  @project_requests Protocol.subset!(
                      ~w(coding_grant coding_projects coding_project_create coding_project_rename
                         coding_project_attach coding_project_detach coding_project_remove
                         coding_project_recaps)
                    )
  @keeping Protocol.subset!(
             ~w(coding_grant coding_project_create coding_project_attach coding_project_detach
                coding_project_remove coding_project_recaps)
           )
  # The requests the home answers itself, from its own store or process:
  # every dictation request, the project requests, the notices
  # and the saved default computer.
  @answered_here Enum.filter(
                   Protocol.types(),
                   &String.starts_with?(&1, "coding_dictation_")
                 ) ++
                   @project_requests ++
                   Protocol.subset!(
                     ~w(coding_inbox coding_notice coding_presented coding_read coding_default)
                   )

  # The device of an app that runs on the home's own computer.
  @local_desktop "local_desktop"

  @doc "What a connection from this computer's own app gives as its device."
  @spec local_desktop() :: String.t()
  def local_desktop, do: @local_desktop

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
         {:ok, name} <- computer_name(opts) do
      local = local_executor(home, repo, opts)
      local |> new_scope(identity, repo, opts) |> Map.put(:name, name) |> hello()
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
         :ok <- started(repo),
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

  # The executor's tree starts before the home's store (`Application`), and
  # looks at once at what waited there over the restart.
  defp started(repo),
    do: if(GenServer.whereis(repo), do: :ok, else: {:error, :repo_unavailable})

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

  @doc "What the home's own computer is called."
  @spec computer_name(keyword()) :: {:ok, String.t()} | {:error, term()}
  def computer_name(opts) when is_list(opts) do
    case Keyword.fetch(opts, :computer_name) do
      {:ok, name} when is_binary(name) -> {:ok, name}
      :error -> ComputerName.read()
    end
  end

  @doc """
  The home's own computer, as the scope of a caller that is no app names it
  (`Coding.Home.Runs`): its store, its executor and the home's epoch, which is the revision
  an app's requests to it name too.
  """
  @spec own_computer(keyword()) :: {:ok, map()} | {:error, term()}
  def own_computer(opts) when is_list(opts) do
    repo = Keyword.get(opts, :repo, Repo)

    with {:ok, home} <- Repo.coding(:home_id, server: repo),
         {:ok, epoch} <- epoch(opts),
         opts = Keyword.put(opts, :epoch, epoch),
         %{executor_id: id} = local when is_binary(id) <- local_executor(home, repo, opts) do
      {:ok, Map.merge(local, %{repo: repo, binding_revision: epoch, opts: opts})}
    else
      :absent -> {:error, :invalid_epoch}
      %{local_error: reason} -> {:error, reason}
      {:error, reason} -> {:error, reason}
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

  defp local_offer(%{local_id: nil, local_error: reason, name: name}) do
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

  defp local_offer(scope) do
    with {:ok, continued} <- home(scope, {:device, scope}),
         {:ok, rev} <- home(scope, {:projects, {:rev, scope}}) do
      target =
        scope
        |> offer(scope.name)
        |> Map.merge(%{continued: continued, projects_rev: rev})
        |> Route.shown(scope, @local_desktop)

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

  @doc """
  What Code can run on now, in the hello's shape: the computers it reaches,
  and each one it cannot with the reason. The scope answered routes to them.
  """
  @spec targets(map()) :: {:ok, map(), map()} | {:error, term()}
  def targets(%{name: _} = scope) do
    with {:ok, local, errors} <- local_offer(scope) do
      {routes, linked, unavailable} = Route.targets(scope)

      view = %{
        targets: Enum.map(local, &AppHarnesses.target(&1, scope)) ++ Enum.reverse(linked),
        unavailable: errors ++ Enum.reverse(unavailable)
      }

      {:ok, Map.put(scope, :routes, routes), view}
    end
  end

  defp hello(scope) do
    always_on = Keyword.get_lazy(scope.opts, :always_on?, &AlwaysOn.here?/0)

    with {:ok, preference} <- home(scope, {:preference, scope}),
         {:ok, scope, reached} <- targets(scope) do
      view =
        Map.merge(reached, %{
          coding_v: Protocol.version(),
          action_window: scope.window,
          expires_at: scope.expires_at,
          preference: preference,
          dictation: Dictation.capability(scope.opts),
          default_agent: AppHarnesses.default(scope)
        })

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
      for vendor <- Harnesses.names(scope.opts) do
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
  # The home's own run is no app, and has a way in of its own (`Coding.Home.Runs`).
  def call(scope, _request) when is_run(scope), do: {:error, :not_authorized}

  def call(%{opts: opts} = scope, request) when is_map(request) do
    with :ok <- enabled(opts),
         :ok <- Protocol.validate(request),
         :ok <- validate_window(scope, request),
         {:ok, scope} <- Route.select(scope, request["executor_id"], authority(request["type"])),
         :ok <- target(scope, request),
         :ok <- authorized(scope, request["type"]),
         :ok <- Attachments.admit(scope, request),
         {:ok, view} <- Requests.once(scope, request, &perform(&1, request)) do
      {:ok, AppHarnesses.answer(view, scope)}
    end
  end

  @doc """
  Continue on the linked computer `id`, for the desktop app of `scope` and with
  nobody asked: that computer is in reach only while its own Coding harnesses
  switch is on, which the owner turned on there. The home asks by itself, so the
  time the app has to act does not bound it. As with any Continue, the app's
  alerts of that computer start with it, so a phone, which the owner carries
  away from there, is asked once.

  A device has one grant of a computer. Where another app of this device holds it,
  one with alerts beside one without, only the owner's own Continue moves it here.
  """
  @spec continue(map(), String.t()) :: {:ok, map()} | {:error, term()}
  def continue(%{client: :desktop, local_id: local} = scope, id)
      when is_binary(id) and id != local do
    with {:ok, there} <- Route.select(scope, id),
         {:ok, false} <- home(there, {:held_by_another, there}) do
      call(%{scope | expires_at: System.system_time(:second) + @window_s}, %{
        "type" => "coding_continue",
        "coding_v" => Protocol.version(),
        "request_id" => Protocol.id(),
        "executor_id" => id,
        "binding_revision" => there.binding_revision,
        "action_window" => scope.window,
        "expected_rev" => 0
      })
    else
      {:ok, true} -> {:error, :continued_by_another_app}
      {:error, reason} -> {:error, reason}
    end
  end

  # Continue itself authorizes this one activation. The durable grant is
  # published only after the chosen computer has acknowledged the binding.
  defp perform(s, %{"type" => "coding_continue"} = request) do
    token = Protocol.id()

    with {:ok, :pending} <- home(s, {:begin_continue, s, token}),
         {:ok, view} <- s |> continued(request, token) |> settled(s, token) do
      :ok = Follow.reconcile(s.opts)
      :ok = Route.changed(s.opts)
      {:ok, view}
    end
  end

  defp perform(s, request) do
    with {:ok, view} <- route(s, request) do
      :ok = announce(s, request["type"])
      if request["type"] in @offering, do: :ok = Route.changed(s.opts)
      if request["type"] in @keeping, do: :ok = Follow.reconcile(s.opts)
      {:ok, view}
    end
  end

  defp continued(s, request, token) do
    check = fn ->
      enabled(s.opts) == :ok and home(s, {:continuing, s, token}) == {:ok, true}
    end

    with {:ok, view} <- Route.call(Map.put(s, :authorized?, check), request),
         true <- view["continued"] == true,
         :ok <- enabled(s.opts),
         :ok <- validate_window(s, request),
         {:ok, current} <- Route.select(s, s.executor_id),
         :ok <- target(current, request),
         {:ok, :granted} <- home(current, {:grant_device, current, token}) do
      {:ok, view}
    else
      false -> {:error, :invalid_receipt}
      {:error, reason} -> {:error, reason}
    end
  end

  # The grant took the ticket. A Continue that came to nothing leaves none.
  defp settled({:ok, view}, _s, _token), do: {:ok, view}

  defp settled({:error, reason}, s, token) do
    with {:error, kept} <- home(s, {:end_continue, s, token}),
         do: Logger.warning("Code could not end a pending Continue: #{inspect(kept)}")

    {:error, reason}
  end

  defp announce(s, type) when type in @index_changes,
    do: Activity.announce(s, {:coding_index, s.executor_id})

  # A project can be on more computers than the one the request names, and what
  # it is called is in the rows of each. A list there is read on from its place,
  # which no longer stands where the project is on that computer (`under/2`).
  defp announce(s, "coding_project_" <> _) do
    :ok = Activity.announce(s, {:coding_refresh, s.executor_id})

    for id <- [s.local_id | Map.keys(s.routes)],
        is_binary(id),
        id != s.executor_id,
        do: :ok = Activity.announce(s, {:coding_index, id})

    :ok
  end

  defp announce(s, type) when type in @refreshes,
    do: Activity.announce(s, {:coding_refresh, s.executor_id})

  defp announce(_, _), do: :ok

  defp authority(type) when type in @home_answers, do: :home

  defp authority(_), do: :executor

  # Whether the inbox may miss something its computer has. A linked one is
  # never asked here, where an app waits: its standing watch brings what it
  # has and says when the home holds all of it (`Follow`).
  defp delayed(%{peer: %{connected: connected}} = s),
    do: {:ok, not (connected and Follow.caught_up?(s))}

  defp delayed(s) do
    with {:ok, n} <- Sync.flush(s, server: s.repo),
         :ok <- if(n > 0, do: Sync.committed(s), else: :ok),
         do: Sync.waiting?(s)
  end

  # Every answer has the wire shape. A computer's comes in it from
  # `Route.call/2`, whichever route it took, and the answers the home gives
  # itself take it here, so a repeated request's kept receipt reads as the
  # first answer did.
  defp route(scope, %{"type" => type} = request) when type in @answered_here do
    with {:ok, view} <- answer(scope, request), do: {:ok, Protocol.wire(view)}
  end

  # A row's project label and revision are the home's own, and no computer's
  # row change tells of them. So the change cursor an app gets also holds what
  # the projects were, read before the computer is asked, and under any other
  # projects it is a place in another list.
  defp route(scope, %{"type" => type} = request) when type in @followed do
    with {:ok, projects} <- home(scope, {:projects, {:rev, scope}}),
         {:ok, request} <- under(request, projects),
         {:ok, view} <- ask(scope, request),
         {:ok, page} <- enrich(scope, view),
         do: {:ok, Map.update!(page, "change_cursor", &(projects <> &1))}
  end

  defp route(scope, %{"type" => "coding_open"} = request) do
    with {:ok, view} <- ask(scope, request), do: enrich(scope, view)
  end

  # A phone has nowhere to catch the browser's answer.
  defp route(%{client: :phone}, %{"type" => "coding_login_begin", "method" => "browser"}),
    do: {:error, :login_unavailable}

  defp route(scope, %{"type" => "coding_login_begin"} = request) do
    with {:ok, view} <- signing_in(checked(scope), request),
         do: {:ok, Map.merge(view, catches(scope, request))}
  end

  defp route(scope, request), do: ask(scope, request)

  defp signing_in(%{peer: _} = scope, request) do
    with {:ok, %{"login_id" => id} = view} <- Route.call(scope, request),
         :ok <- LinkedLogin.watch(scope, request, id),
         do: {:ok, view}
  end

  defp signing_in(scope, request), do: Route.call(scope, request)

  # Who catches the answer the vendor sends the browser back with: the CLI
  # where the app runs on the same computer, else the app, which passes it on.
  defp catches(scope, %{"method" => "browser"}) do
    here? = Route.this_computer?(scope, computer(scope))
    %{"callback" => if(here?, do: "cli", else: "app")}
  end

  defp catches(_scope, _request), do: %{}

  defp computer(%{peer: %{device_id: id}}), do: id
  defp computer(_scope), do: @local_desktop

  defp ask(scope, request), do: Route.call(checked(scope), request)

  defp checked(scope), do: Map.put(scope, :authorized?, fn -> permitted?(scope) end)

  defp under(%{"type" => "coding_changes", "cursor" => cursor} = request, projects) do
    size = byte_size(projects)

    case cursor do
      <<^projects::binary-size(size), place::binary>> -> {:ok, %{request | "cursor" => place}}
      _ -> {:error, :stale_page}
    end
  end

  defp under(request, _projects), do: {:ok, request}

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
    limit = Map.get(req, "limit", 50)

    op =
      if from = req["after"],
        do: {:inbox_changes, scope, from, limit},
        else: {:inbox, scope, req["before"], limit}

    with {:ok, delayed} <- delayed(scope),
         {:ok, page} <- home(scope, op),
         do: inbox(scope, page, delayed)
  end

  defp answer(scope, %{"type" => "coding_notice", "notice_id" => id}) do
    with {:ok, notice} <- home(scope, {:notice, scope, id}),
         {:ok, [named]} <- named(scope, [notice]),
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

  defp answer(scope, %{"type" => "coding_read", "through" => through} = req) do
    with {:ok, read} <- home(scope, {:read, scope, through, req["task_id"]}),
         :ok <- told(scope, read),
         do: {:ok, %{through: through, read: length(read)}}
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

  defp inbox(_s, :reload, delayed), do: {:ok, %{reload: true, delayed: delayed}}

  defp inbox(s, page, delayed) do
    with {:ok, entries} <- named(s, page.entries),
         do: {:ok, Map.merge(page, %{entries: entries, delayed: delayed})}
  end

  defp told(_s, []), do: :ok

  defp told(s, read) do
    Enum.each(read, fn notice -> :ok = Telemetry.notice(notice, :read) end)
    Sync.committed(s)
  end

  # A session's title and folder name are its computer's to say, for each
  # answer, and its project's name follows from them. The home keeps none.
  defp named(_s, []), do: {:ok, []}

  defp named(s, items) do
    ids = items |> Enum.map(& &1.task_id) |> Enum.uniq()

    with {:ok, names} <- Sync.names(s, ids),
         pairs = for(id <- ids, do: [id, names[id][:project_id]]),
         {:ok, info} <- home(s, {:row_info, s, pairs}) do
      {:ok, Enum.map(items, &Map.merge(&1, name(names[&1.task_id], info[&1.task_id])))}
    end
  end

  defp name(known, info) do
    %{
      title: known[:title],
      folder_name: known[:folder_name],
      project_label: info.project_label
    }
  end

  @doc "Withdraw the pairing at its home. The trust store has already removed the device."
  @spec revoke(String.t(), keyword()) :: :ok
  def revoke(device, opts \\ []) when is_binary(device) and device != "" and is_list(opts) do
    :ok = Repo.revoke_coding_device(Keyword.get(opts, :repo, Repo), device)
    :ok = disconnect(Keyword.get(opts, :registry, FermixCore.Coding.Registry), device)
    # The device can be one of the home's computers.
    Route.changed(opts)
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
  def permitted?(scope, id, op), do: permit(scope, id, op) == :ok

  @doc """
  Whether an answer of that computer may still go to this device. The error is
  the computer's own reason, or `:not_authorized` only when the device's access
  is gone. A request that does work has done it by now, so its error is
  `:outcome_unknown`: told of a refusal, an app would send it again.
  """
  @spec permit(map(), String.t(), String.t()) :: :ok | {:error, term()}
  def permit(scope, id, op) when is_map(scope) and is_binary(id) and is_binary(op) do
    with {:ok, target} <- Route.select(scope, id, authority(op)),
         :ok <- enabled(target.opts),
         {:ok, true} <- home(target, {:device, target}) do
      :ok
    else
      {:ok, false} ->
        {:error, :not_authorized}

      {:error, reason} ->
        {:error, if(Coding.effect?(Coding.operation(op)), do: :outcome_unknown, else: reason)}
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
