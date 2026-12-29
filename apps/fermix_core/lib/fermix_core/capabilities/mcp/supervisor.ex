defmodule FermixCore.Capabilities.MCP.Supervisor do
  @moduledoc """
  Top-level MCP supervisor. Owns the per-server discovery + registration
  GenServers, the `MCP.Registry` client lookup table, and the
  `MCP.Naming` ETS table.

  The server list is `[mcp.servers.*]` TOML specs (`Application.get_env(
  :fermix_core, :mcp_servers, [])`) plus the plugin-owned specs
  `Plugins.Dist.McpSource` materializes from enabled `mcp`-rail plugins
  (M8 §8.2). A server config map (parsed by `MCP.Config` or built by
  `McpSource`) carries `name`, `command`, `args`, `env`, `pass_env`, and
  `tools_overrides`; plugin specs add `prefix`, `cwd`, and
  `capability_metadata`.

  Each per-server sub-supervisor contains the Anubis client child (built by
  the configured `:anubis_starter`, default `AnubisStarter.Default`) plus the
  `MCP.Server` discovery process. The two are linked under `:one_for_all`, so
  a transport crash bounces the client and the discovery process together.

  One bad server isolates inside its own subtree. The other servers keep
  running.

  Servers run in the home's one engine. `:serve?` says whether this tree is
  that engine's (`FermixCore.Application` passes whether the boot is the
  daemon's; a supervisor started without it does not serve), and the
  registry the tree starts keeps the answer (`MCP.Registry.serves?/1`),
  which `reload/2` and `restart_server/3` ask of the tree they are given,
  never of the registry their options name. A tree that does not serve
  starts no server: none at its start, none on a `reload/2`, whose desired
  list is then empty and is never read from the configuration, and none
  when asked for one (`restart_server/3` answers `{:error, :not_serving}`).
  Its registry and its remote-call budget are still there, so a lookup, a
  stop and a tool list are answered as for a server that is not running.

  `reload/2` diffs the running per-server children against the current
  desired list (TOML ++ plugin specs): new specs start, removed specs stop
  (disabling an `mcp` plugin stops its child process), and unchanged specs
  — identified by the child id `{:mcp_server_supervisor, source_id, spec_hash}`
  — are left running. The hash leaves out the spec's tool overrides (M74 E2):
  a switched tool keeps the subtree and its client running and replaces only
  the `MCP.Server` that registers the tools, so switching a tool never
  cold-starts the server's program.

  The TOML servers are the ones `runs?/1` answers for: startable by their
  configuration (`MCP.Config.startable?/1`: a disabled server stays in the
  file and is not started), with every value they need in the secret store
  (`MCP.Secrets.complete?/1`: all they declare but a client secret). A stdio
  server's environment, an operator's or a plugin helper's, is built by its
  own `StdioTransport`, never resolved into its spec here. An operator
  `http` server runs on the remote rail, under its own `Remote.Owner`, with no
  signed contract: its tools register as a stdio server's do, and calls go to
  the owner through `Caller.OperatorRemote` (M74 E4).

  Child identity is **source-qualified** (M27 §7.3): `{:plugin, "acme"}` for a
  plugin-owned server, `{:operator, "acme"}` for a `[mcp.servers.acme]` TOML
  one. Two servers may share a name; they can never share an identity, so
  stopping the plugin client can never stop the operator's.

  `reload/2` is a best-effort fan-out whose child identity hashes the
  *non-secret* spec, so it cannot observe a credential change. Credential
  rotation, disable, and forget use `stop_server/3` and `restart_server/3`
  instead: they are synchronous, source-qualified, and prove process death.

  `reload/2`, `stop_server/3` and `restart_server/3` run in the callers'
  processes, one at a time per tree (`in_turn/2`), and a start reads its spec
  inside its turn, never from its caller. A settings write followed by a
  reload therefore has the last word: a check, a sign-in or a stored secret
  that starts a server beside it starts what is configured by then, or
  nothing.
  """

  use Supervisor
  require Logger

  alias FermixCore.Capabilities.MCP.AnubisStarter
  alias FermixCore.Capabilities.MCP.Caller.OperatorRemote, as: OperatorRemoteCaller
  alias FermixCore.Capabilities.MCP.Caller.Remote, as: RemoteCaller
  alias FermixCore.Capabilities.MCP.Config, as: McpConfig
  alias FermixCore.Capabilities.MCP.Discoverer.Anubis, as: AnubisDiscoverer
  alias FermixCore.Capabilities.MCP.LoginPath
  alias FermixCore.Capabilities.MCP.Naming
  alias FermixCore.Capabilities.MCP.Registry, as: McpRegistry
  alias FermixCore.Capabilities.MCP.Remote.Budget
  alias FermixCore.Capabilities.MCP.Remote.Owner, as: RemoteOwner
  alias FermixCore.Capabilities.MCP.RuntimeStatus
  alias FermixCore.Capabilities.MCP.Secrets, as: McpSecrets
  alias FermixCore.Capabilities.MCP.Server, as: McpServer
  alias FermixCore.Plugins.Dist.McpSource

  # A stop first asks the owner for an orderly protocol teardown, then uses the
  # supervisor's termination path, then requires proof of death. The three
  # budgets sum to the 15-second total deadline (§7.5).
  @teardown_ms 10_000
  @kill_grace_ms 5_000

  # How long a caller waits for its turn, and how often it asks. A turn is
  # stops and starts: at most 15 seconds for each program that does not end
  # when asked, and ten for a slow login shell.
  @turn_wait_ms 60_000
  @turn_poll_ms 50

  @type source_id :: {atom(), String.t()}

  @type opt ::
          {:name, atom()}
          | {:serve?, boolean()}
          | {:servers, [map()]}
          | {:capability_registry, GenServer.server()}
          | {:mcp_registry, GenServer.server() | nil}
          | {:runtime_status, GenServer.server() | nil}
          | {:login_path, GenServer.server()}
          | {:anubis_starter, module()}

  @type reload_summary :: %{
          started: [String.t()],
          stopped: [String.t()],
          unchanged: [String.t()],
          failed: [String.t()]
        }

  @spec start_link([opt()]) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    Supervisor.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  def init(opts) do
    Naming.init()
    config = collaborators(opts)
    serve? = Keyword.get(opts, :serve?, false)

    children =
      [
        {McpRegistry, name: config.mcp_registry, serve?: serve?},
        {Budget, name: config.budget}
      ] ++ Enum.map(boot_servers(serve?, opts), &child_spec_for(&1, config))

    Supervisor.init(children, strategy: :one_for_one)
  end

  # The servers a tree starts with: the configured ones where it serves; where
  # it does not, none, and the configured list is not read (`desired_servers/2`).
  defp boot_servers(true, opts), do: Keyword.get_lazy(opts, :servers, &default_servers!/0)
  defp boot_servers(false, _opts), do: []

  @doc """
  Re-derive the desired server list and reconcile the running children
  against it: start specs that are not running, stop children whose spec is
  gone, leave unchanged specs alone (same name + same spec → same child id
  → the running child keeps its pid). Called from `Plugins.Runtime.reload/1`
  after a plugin/config change.

  Opts mirror `init/1`'s collaborator opts plus `:servers` to override the
  desired list (tests).
  """
  @spec reload() :: {:ok, reload_summary()} | {:error, term()}
  def reload, do: reload(__MODULE__, [])

  @spec reload(Supervisor.supervisor(), keyword()) ::
          {:ok, reload_summary()} | {:error, term()}
  def reload(supervisor, opts) when is_list(opts) do
    in_turn(supervisor, fn ->
      with {:ok, servers} <- desired_servers(opts, serves?(supervisor)) do
        {:ok, apply_server_diff(supervisor, servers, collaborators(opts))}
      end
    end)
  end

  @doc """
  Stop one source-qualified server and **prove** it stopped.

  The owner is asked for an orderly protocol teardown first (at most
  #{@teardown_ms}ms), then the supervisor's termination path runs, then `:DOWN`
  must arrive within the #{@kill_grace_ms}ms kill grace. Anything else is an
  error: a credential rotation that commits a new PAT while the old in-memory
  bearer is still alive somewhere is exactly the failure this refuses to
  report as success.
  """
  @spec stop_server(source_id()) :: :ok | {:error, term()}
  def stop_server(source_id), do: stop_server(__MODULE__, source_id, [])

  @spec stop_server(Supervisor.supervisor(), source_id(), keyword()) :: :ok | {:error, term()}
  def stop_server(supervisor, {kind, name} = source_id, opts \\ [])
      when is_atom(kind) and is_binary(name) and is_list(opts) do
    in_turn(supervisor, fn -> stop_running(supervisor, source_id, opts) end)
  end

  defp stop_running(supervisor, source_id, opts) do
    case find_child(supervisor, source_id) do
      # Nothing running for this source: there is no client left holding a
      # credential, which is precisely what the caller needed proven.
      :error -> :ok
      {:ok, id, pid} -> quiesce(supervisor, source_id, id, pid, opts)
    end
  end

  @doc """
  Stop a source-qualified server, prove it stopped, then start it from what the
  configuration says of it now. A start failure is reported with the old client
  already stopped.

  A source the configuration does not run (turned off, removed, or waiting for
  a value) is not started, and what still runs of it is the `reload/2` of that
  change to stop: `{:error, :not_desired}`. A tree that does not serve runs none
  to stop and starts none: it answers `{:error, :not_serving}`, and reads
  nothing. Opts are `reload/2`'s.
  """
  @spec restart_server(source_id()) :: {:ok, pid()} | {:error, term()}
  def restart_server(source_id), do: restart_server(__MODULE__, source_id, [])

  @spec restart_server(Supervisor.supervisor(), source_id(), keyword()) ::
          {:ok, pid()} | {:error, term()}
  def restart_server(supervisor, {kind, name} = source_id, opts)
      when is_atom(kind) and is_binary(name) and is_list(opts) do
    in_turn(supervisor, fn ->
      with :ok <- serving(supervisor),
           {:ok, server} <- desired_server(source_id, opts),
           :ok <- stop_running(supervisor, source_id, opts) do
        Supervisor.start_child(supervisor, child_spec_for(server, collaborators(opts)))
      end
    end)
  end

  defp serving(supervisor) do
    if serves?(supervisor), do: :ok, else: {:error, :not_serving}
  end

  # One change to a tree's servers at a time, in the caller's own process: the
  # work can take a stop's 15 seconds, and a process that did it for everyone
  # would answer nobody meanwhile. The lock is this node's alone and is let go
  # if its holder dies. It does not count a second turn of the same process, so
  # nothing inside a turn asks for one.
  defp in_turn(supervisor, fun) do
    lock = {{__MODULE__, GenServer.whereis(supervisor)}, self()}
    take_turn(lock, fun, now_ms() + @turn_wait_ms)
  end

  # Asked at a pace of its own: `:global`'s waits between two asks are random
  # and grow to eight seconds, which a turn long free would still be waited for.
  defp take_turn(lock, fun, deadline) do
    case :global.trans(lock, fun, [node()], 0) do
      :aborted -> ask_again(lock, fun, deadline)
      result -> result
    end
  end

  defp ask_again(lock, fun, deadline) do
    if now_ms() >= deadline do
      Logger.error("MCP servers: a change waited #{@turn_wait_ms}ms for its turn and gave up")
      {:error, :busy}
    else
      Process.sleep(@turn_poll_ms)
      take_turn(lock, fun, deadline)
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  # What this tree's start said of servers, kept by the registry it started
  # and asked of the tree itself: a caller's options name the registry a
  # started server publishes in, which another tree may own.
  defp serves?(supervisor) do
    {McpRegistry, registry, _type, _modules} =
      supervisor |> Supervisor.which_children() |> List.keyfind(McpRegistry, 0)

    McpRegistry.serves?(registry)
  end

  @doc """
  Whether this engine runs MCP servers at all: only the home's daemon does. One
  that does not, and a verb with no tree, hold no status that means anything.
  """
  @spec serving?(atom()) :: boolean()
  def serving?(registry \\ McpRegistry) when is_atom(registry) do
    case Process.whereis(registry) do
      nil -> false
      pid -> McpRegistry.serves?(pid)
    end
  end

  @doc """
  Whether `source_id`'s subtree is running. A server whose last status is a
  failure is being started again while its subtree runs, and has stopped
  trying once the subtree is gone: one status read cannot tell those apart
  (M74 E3).
  """
  @spec subtree_alive?(source_id()) :: boolean()
  def subtree_alive?(source_id), do: subtree_alive?(__MODULE__, source_id)

  @spec subtree_alive?(Supervisor.supervisor(), source_id()) :: boolean()
  def subtree_alive?(supervisor, {kind, name} = source_id) when is_atom(kind) and is_binary(name),
    do: find_child(supervisor, source_id) != :error

  @doc """
  Asks a running server for its tool list once more, through the discoverer
  its subtree was started with and the client it published: what a check
  measures. A server not running has no client to ask.
  """
  @spec list_tools(source_id(), map()) :: {:ok, [map()]} | {:error, term()}
  def list_tools(source_id, server), do: list_tools(source_id, server, [])

  @spec list_tools(source_id(), map(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_tools({kind, name} = source_id, server, opts)
      when is_atom(kind) and is_binary(name) and is_map(server) and is_list(opts) do
    registry = Keyword.get(opts, :mcp_registry, McpRegistry)

    with {:ok, client} <- McpRegistry.lookup_client(registry, source_id) do
      discoverer_for(server).list_tools(client)
    end
  end

  defp collaborators(opts) do
    mcp_registry = Keyword.get(opts, :mcp_registry, McpRegistry)

    %{
      capability_registry:
        Keyword.get(opts, :capability_registry, FermixCore.Capabilities.Registry),
      mcp_registry: mcp_registry,
      runtime_status: Keyword.get(opts, :runtime_status, RuntimeStatus),
      login_path: Keyword.get(opts, :login_path, LoginPath),
      budget: Keyword.get(opts, :budget, budget_name(mcp_registry)),
      anubis_starter: Keyword.get(opts, :anubis_starter, AnubisStarter.Default)
    }
  end

  # One remote-call budget per MCP tree, named after that tree's registry: two
  # supervisors (production and a test's) must not fight over one registered
  # name, and a budget shared across trees would let one tree's turn spend
  # another's ceiling.
  defp budget_name(registry) when is_atom(registry), do: :"#{registry}.Budget"

  # A tree that does not serve desires no server, and the configured list is
  # not read for it: reading the plugins' specs writes a signed-in plugin's
  # token file and deletes the others (`McpSource.server_specs/0`), which are
  # the daemon's to keep.
  defp desired_servers(_opts, false), do: {:ok, []}

  defp desired_servers(opts, true) do
    case Keyword.fetch(opts, :servers) do
      {:ok, servers} ->
        {:ok, servers}

      :error ->
        with {:ok, plugin_specs} <- McpSource.server_specs() do
          {:ok, toml_servers() ++ plugin_specs}
        end
    end
  end

  defp desired_server(source_id, opts) do
    with {:ok, servers} <- desired_beside(source_id, Keyword.fetch(opts, :servers)) do
      case Enum.find(servers, &(source_id(&1) == source_id)) do
        nil -> {:error, :not_desired}
        server -> {:ok, server}
      end
    end
  end

  # Only the source's own half is read: a plugin's spec is built with the other
  # plugins' (`McpSource.server_specs/0` keeps their token files), and an
  # operator server's values are looked up for that server alone.
  defp desired_beside(_source_id, {:ok, servers}), do: {:ok, servers}
  defp desired_beside({:plugin, _name}, :error), do: McpSource.server_specs()

  defp desired_beside({:operator, name}, :error),
    do: {:ok, Enum.filter(McpConfig.configured(), &(&1.name == name and runs?(&1)))}

  defp apply_server_diff(supervisor, servers, config) do
    desired = Enum.map(servers, fn server -> {server_child_id(server), server} end)
    desired_ids = MapSet.new(desired, &elem(&1, 0))
    current_ids = current_server_ids(supervisor)

    stopped =
      current_ids
      |> Enum.reject(&MapSet.member?(desired_ids, &1))
      |> Enum.map(&stop_child(supervisor, &1))

    start_results =
      desired
      |> Enum.reject(fn {id, _server} -> id in current_ids end)
      |> Enum.map(fn {_id, server} -> start_server(supervisor, server, config) end)

    retool_results =
      desired
      |> Enum.filter(fn {id, _server} -> id in current_ids end)
      |> Enum.map(fn {id, server} -> retool(supervisor, id, server) end)

    %{
      started: for({:ok, name} <- start_results, do: name),
      failed: for({:error, name} <- start_results ++ retool_results, do: name),
      stopped: stopped,
      unchanged:
        current_ids |> Enum.filter(&MapSet.member?(desired_ids, &1)) |> Enum.map(&id_name/1)
    }
  end

  defp current_server_ids(supervisor) do
    supervisor
    |> Supervisor.which_children()
    |> Enum.flat_map(fn
      {{:mcp_server_supervisor, _source_id, _hash} = id, _pid, _type, _modules} -> [id]
      _other_child -> []
    end)
  end

  defp find_child(supervisor, source_id) do
    supervisor
    |> Supervisor.which_children()
    |> Enum.find_value(:error, fn
      {{:mcp_server_supervisor, ^source_id, _hash} = id, pid, _type, _modules} when is_pid(pid) ->
        {:ok, id, pid}

      _other_child ->
        nil
    end)
  end

  # Monitor BEFORE anything else: the proof of death has to be armed before the
  # thing that causes it. Every step then runs against one absolute deadline, so
  # a wedged owner cannot spend the budget the termination path still needs.
  defp quiesce(supervisor, source_id, id, pid, opts) do
    deadline = System.monotonic_time(:millisecond) + @teardown_ms + @kill_grace_ms
    ref = Process.monitor(pid)

    _ = bounded(fn -> teardown_owner(source_id, opts) end, @teardown_ms)
    _ = bounded(fn -> Supervisor.terminate_child(supervisor, id) end, remaining(deadline))
    _ = Supervisor.delete_child(supervisor, id)

    await_down(ref, source_id, min(@kill_grace_ms, remaining(deadline)))
  end

  defp teardown_owner(source_id, opts) do
    case owner_pid(source_id, opts) do
      {:ok, owner} -> RemoteOwner.teardown(owner)
      :error -> :ok
    end
  end

  # The owner registered in `RuntimeStatus` answers `:teardown`: a remote owner
  # closes its authenticated session, a stdio server's transport ends its
  # program.
  defp owner_pid(source_id, opts) do
    status_server = Keyword.get(opts, :runtime_status, RuntimeStatus)

    if alive?(status_server) do
      with {:ok, owner, _generation} <- RuntimeStatus.owner(status_server, source_id),
           do: {:ok, owner}
    else
      :error
    end
  end

  # Unlinked on purpose: a step that crashes or hangs — a wedged owner, a
  # subtree that ignores its shutdown — must not take down the caller that is
  # trying to stop it. The step's return value is not the proof of anything;
  # the monitor is.
  defp bounded(fun, budget_ms) do
    {pid, ref} = spawn_monitor(fun)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      budget_ms ->
        Process.demonitor(ref, [:flush])
        Process.exit(pid, :kill)
        :timeout
    end
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 1)

  # Death is proven by the monitor, never inferred from `terminate_child`
  # returning: a subtree that ignored its shutdown is exactly the case the
  # caller must not treat as stopped.
  defp await_down(ref, source_id, grace_ms) do
    receive do
      {:DOWN, ^ref, :process, _pid, _reason} -> :ok
    after
      grace_ms ->
        Process.demonitor(ref, [:flush])
        {:error, {:stop_not_proven, source_id}}
    end
  end

  defp alive?(nil), do: false
  defp alive?(pid) when is_pid(pid), do: Process.alive?(pid)
  defp alive?(name) when is_atom(name), do: Process.whereis(name) != nil

  defp start_server(supervisor, server, config) do
    case Supervisor.start_child(supervisor, child_spec_for(server, config)) do
      {:ok, _pid} ->
        {:ok, server.name}

      {:error, reason} ->
        Logger.error("MCP server #{server.name} failed to start on reload: #{inspect(reason)}")
        {:error, server.name}
    end
  rescue
    # refuse_remote_env! refuses a blended spec loudly; on the reload path one
    # bad server must not abort the whole diff.
    error in ArgumentError ->
      Logger.error("MCP server #{server.name} rejected on reload: #{Exception.message(error)}")
      {:error, server.name}
  end

  # `:temporary` children drop their spec when they terminate, so the
  # delete is usually a no-op — kept for the not-yet-terminated case. This is
  # the reload diff's best-effort stop; `stop_server/3` is the one that proves
  # death.
  defp stop_child(supervisor, id) do
    _ = Supervisor.terminate_child(supervisor, id)
    _ = Supervisor.delete_child(supervisor, id)
    id_name(id)
  end

  defp id_name({:mcp_server_supervisor, {_kind, name}, _hash}), do: name

  # A running server whose desired overrides differ from the ones its
  # `MCP.Server` was started with gets a new `MCP.Server` carrying them. Only
  # that child is replaced: the client and the program it runs keep running,
  # and because the replacement's own child spec carries the new overrides, a
  # later restart of the subtree keeps the switch too.
  defp retool(supervisor, id, server) do
    overrides = Map.get(server, :tools_overrides, %{})

    case registration(supervisor, id, {:mcp_server, server.name}) do
      {:ok, subtree, spec} -> replace_registration(subtree, spec, overrides, server.name)
      :gone -> {:ok, server.name}
    end
  end

  # The subtree can end between listing it and reading it: a server that gave
  # up shuts its own subtree down. Then there is nothing left to switch.
  defp registration(supervisor, id, child) do
    with {:ok, subtree} <- subtree(supervisor, id),
         {:ok, spec} <- :supervisor.get_childspec(subtree, child) do
      {:ok, subtree, spec}
    else
      :error -> :gone
      {:error, :not_found} -> :gone
    end
  catch
    :exit, {:noproc, _call} -> :gone
  end

  defp subtree(supervisor, id) do
    case List.keyfind(Supervisor.which_children(supervisor), id, 0) do
      {^id, pid, _type, _modules} when is_pid(pid) -> {:ok, pid}
      _absent -> :error
    end
  end

  defp replace_registration(
         subtree,
         %{id: child, start: {mod, fun, [opts]}} = spec,
         overrides,
         name
       ) do
    if Keyword.get(opts, :tools_overrides, %{}) == overrides do
      {:ok, name}
    else
      spec = %{spec | start: {mod, fun, [Keyword.put(opts, :tools_overrides, overrides)]}}
      restart_registration(subtree, child, spec, name)
    end
  end

  # `terminate_child/2` is the supervisor's own stop, which never triggers the
  # subtree's `auto_shutdown`, so the client stays up while its registration
  # process is swapped.
  defp restart_registration(subtree, child, spec, name) do
    with :ok <- Supervisor.terminate_child(subtree, child),
         :ok <- Supervisor.delete_child(subtree, child),
         {:ok, _pid} <- Supervisor.start_child(subtree, spec) do
      {:ok, name}
    else
      {:error, reason} ->
        Logger.error("MCP server #{name} kept its previous tool switches: #{inspect(reason)}")
        {:error, name}
    end
  end

  # Child identity = source-qualified id + hash of the spec without its tool
  # overrides: an unchanged spec maps to the same id and is never restarted; a
  # changed spec for the same source maps to a new id (old stops, new starts);
  # a changed tool switch keeps the id (`retool/3`).
  #
  # The hash covers the non-secret spec only — the `auth_ref` is opaque, so a
  # rotated credential does NOT change this id. That is why rotation must go
  # through `stop_server/3`, never `reload/2`.
  defp server_child_id(server) do
    {:mcp_server_supervisor, source_id(server),
     :erlang.phash2(Map.delete(server, :tools_overrides))}
  end

  # A spec that names no source came from the operator rail: `[mcp.servers.*]`
  # TOML has no source field by construction, while every plugin-owned spec
  # `McpSource` builds carries `{:plugin, name}`.
  defp source_id(%{source_id: {kind, name}}) when is_atom(kind) and is_binary(name),
    do: {kind, name}

  defp source_id(%{name: name}) when is_binary(name), do: {:operator, name}

  defp child_spec_for(server, config) do
    id = server_child_id(server)
    server = server |> Map.put(:source_id, source_id(server)) |> refuse_remote_env!()

    %{children: anubis_children, client_name: anubis_client} =
      config.anubis_starter.child_specs_for(server, config)

    # `:transient` + `significant: true` (paired with the sub-supervisor's
    # `auto_shutdown: :any_significant`) makes the server's own give-up terminal:
    # after exhausting discovery retries it exits `:normal`, which a transient
    # child is not restarted from, and the auto_shutdown tears the whole subtree
    # (Anubis client included) down instead of respawning it forever. A genuine
    # abnormal crash (transport blip) is still restarted — transient recovers on
    # abnormal exits, and one_for_all re-runs discovery when the client bounces.
    server_spec =
      Supervisor.child_spec(
        {McpServer, server_opts(server, config, anubis_client)},
        id: {:mcp_server, server.name},
        restart: :transient,
        significant: true
      )

    children = anubis_children ++ [server_spec]

    %{
      id: id,
      start:
        {Supervisor, :start_link,
         [
           children,
           [
             strategy: :one_for_all,
             max_restarts: 3,
             max_seconds: 60,
             auto_shutdown: :any_significant
           ]
         ]},
      type: :supervisor,
      restart: :temporary
    }
  end

  defp server_opts(server, config, anubis_client) do
    # Explicit `:client` in the server map (test-supplied) wins. Otherwise the
    # Anubis starter's spawned client name is the production default.
    client = Map.get(server, :client) || anubis_client

    [
      server_name: server.name,
      source_id: source_id(server),
      tools_overrides: Map.get(server, :tools_overrides, %{}),
      capability_registry: config.capability_registry,
      mcp_registry: config.mcp_registry,
      runtime_status: config.runtime_status,
      budget: config.budget
    ]
    |> maybe_put(:client, client)
    |> maybe_put(:discoverer, discoverer_for(server))
    |> maybe_put(:caller, caller_for(server))
    |> maybe_put(:contract, contract_for(server))
    |> maybe_put(:name_prefix, Map.get(server, :prefix))
    |> maybe_put(:extra_metadata, Map.get(server, :capability_metadata))
    |> maybe_put(:max_discovery_attempts, Map.get(server, :max_discovery_attempts))
    |> maybe_put(:retry_base_ms, Map.get(server, :retry_base_ms))
    |> maybe_put(:first_connection_ms, Map.get(server, :first_connection_ms))
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  # A remote server's tool list comes from its own connection owner, over the
  # session that owner already authenticated — there is no Anubis client to ask.
  defp discoverer_for(%{discoverer: discoverer}), do: discoverer

  defp discoverer_for(%{transport: remote}) when remote in [:streamable_http, :http],
    do: RemoteOwner

  defp discoverer_for(_server), do: AnubisDiscoverer

  # A remote plugin source dispatches through its allowlisted proxy, never a raw
  # client (M27 §7.6). The signed spec itself is the contract enforcer's input.
  # An operator's remote server has no signed contract and calls its owner.
  defp caller_for(%{caller: caller}), do: caller
  defp caller_for(%{transport: :streamable_http}), do: RemoteCaller
  defp caller_for(%{transport: :http}), do: OperatorRemoteCaller
  defp caller_for(_server), do: nil

  defp contract_for(%{transport: :streamable_http} = server), do: server
  defp contract_for(_server), do: nil

  # A remote spec describes an HTTPS endpoint, not a process: it has no
  # environment to build, and `env`/`pass_env` on one would be a
  # half-local/half-remote spec (§7.3), refused loudly. Every other server
  # passes: a stdio one's `StdioTransport` builds its environment in its own
  # process, so no value it reads is ever in this spec (M74 E3), and an
  # operator http server's header values are read by its session (M74 E4).
  defp refuse_remote_env!(%{transport: :streamable_http} = server) do
    leaked = Enum.filter([:env, :pass_env], &Map.has_key?(server, &1))

    if leaked == [],
      do: server,
      else:
        raise(
          ArgumentError,
          "remote MCP server #{server.name} must not declare #{inspect(leaked)}"
        )
  end

  defp refuse_remote_env!(server), do: server

  @doc """
  Whether the daemon runs this operator server now: its configuration starts
  it (`MCP.Config.startable?/1`) and every value it declares is in the secret
  store. A value is read by the server's transport, not carried in its spec,
  so one that is missing keeps the server from starting rather than starting
  it without.
  """
  @spec runs?(McpConfig.server_config()) :: boolean()
  def runs?(server), do: McpConfig.startable?(server) and McpSecrets.complete?(server)

  defp toml_servers, do: Enum.filter(McpConfig.configured(), &runs?/1)

  # Boot path: a registry that cannot even be read is a corrupt install —
  # fail loud at the boundary rather than booting with half the surface.
  defp default_servers! do
    case McpSource.server_specs() do
      {:ok, plugin_specs} ->
        toml_servers() ++ plugin_specs

      {:error, reason} ->
        raise ArgumentError,
              "MCP plugin server specs could not be built: #{inspect(reason)}"
    end
  end
end
