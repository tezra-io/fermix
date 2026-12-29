defmodule FermixCore.Management.Plugins do
  @moduledoc """
  The `plugins.*` methods: the integrations surface, over the registry, the
  baked catalog and `Plugins.Config` (M34 native setup §5.6, §7.3).

  `plugins.list` is one read of the union the browser door already shows —
  installed plugins from the registry, the rest of the catalog index as
  not-yet-installed rows — projected into the one row shape every verb also
  answers with. Every word on a row is the daemon's (`Plugins.Row`); a client
  arranges them.

  Five verbs are requests because they finish at once: enable, disable,
  disconnect, one manifest setting, one sign-in client. Four are jobs because
  they wait on a network or a person: the install, the health check, the
  workspace discovery and the workspace binding. The credential half never
  appears here at all: a plugin's own token arrives through
  `secret.set plugin:<name>`, a sign-in client's secret through
  `secret.set oauth_client:<provider>`, and a plugin's browser sign-in through
  `auth.start plugin:<name>`.

  Native driver features (computer use, computer history, the meeting
  notetaker) are deliberately absent from this listing even where the catalog
  carries an entry for their sidecar: they are settings sections with their own
  panes, and a row here would be a second switch for one key. The browser door
  drops them from its own card grid for the same reason.
  """

  alias FermixCore.Auth.OAuthProviders
  alias FermixCore.Auth.Redaction
  alias FermixCore.Capabilities.MCP.RuntimeStatus
  alias FermixCore.Capabilities.MCP.Supervisor, as: McpSupervisor
  alias FermixCore.ComputerUse.SidecarInstaller
  alias FermixCore.Management.Jobs
  alias FermixCore.Management.Plugins.Connection
  alias FermixCore.Management.Plugins.Discovery
  alias FermixCore.Management.Plugins.Row
  alias FermixCore.Plugins.Auth, as: PluginAuth
  alias FermixCore.Plugins.Catalog
  alias FermixCore.Plugins.Config
  alias FermixCore.Plugins.Dist.Installer
  alias FermixCore.Plugins.Dist.McpSource
  alias FermixCore.Plugins.Health
  alias FermixCore.Plugins.Plugin
  alias FermixCore.Plugins.Registry
  alias FermixCore.Plugins.RemoteSetup
  alias FermixCore.Plugins.Runtime
  alias FermixCore.Plugins.Status

  require Logger

  @max_setting_bytes 4_096

  # Published once so the refusal and the reason it exists sit together: the row
  # for such a provider carries an empty `regions`, which is the daemon saying
  # there is nothing here to choose.
  @no_region_sentence "This provider signs in to one region, so there is no region to choose."

  # A helper Fermix wants and holds nothing about was never started: its start
  # was refused, or its spec could not be built, and the log says why.
  @never_started %{status: :remote_unreachable, detail: :spawn_failed, stderr_tail: []}

  @type error ::
          {:invalid_params, String.t(), String.t()}
          | {:busy, String.t()}
          | {:unavailable, String.t()}
          | {:external_change, [String.t()]}
          | {:config_unreadable, String.t()}

  @doc "Every plugin this daemon can show, and every sign-in client they need."
  @spec list(keyword()) :: {:ok, map()} | {:error, error()}
  def list(opts \\ []) when is_list(opts) do
    case Catalog.overview(dist_opts(opts)) do
      {:ok, overview} -> {:ok, project(overview, opts)}
      {:error, reason} -> refuse("the plugin catalog could not be read", reason)
    end
  end

  @doc "Turns one installed plugin on, and answers with its row."
  @spec enable(String.t(), keyword()) :: {:ok, map()} | {:error, error()}
  def enable(name, opts \\ []) when is_binary(name) and is_list(opts) do
    write(name, opts, fn -> Config.enable(name) end)
  end

  @doc "Turns one plugin off, and answers with its row."
  @spec disable(String.t(), keyword()) :: {:ok, map()} | {:error, error()}
  def disable(name, opts \\ []) when is_binary(name) and is_list(opts) do
    write(name, opts, fn -> Config.disable(name) end)
  end

  @doc """
  Forgets the credential behind one plugin, and answers with its row.

  Local only: an OAuth session is deleted here, a stored token is removed from
  the keychain, and neither is revoked upstream.
  """
  @spec disconnect(String.t(), keyword()) :: {:ok, map()} | {:error, error()}
  def disconnect(name, opts \\ []) when is_binary(name) and is_list(opts) do
    with {:ok, plugin} <- fetch_plugin(name, opts) do
      write(name, opts, fn -> forget_credential(plugin, opts) end)
    end
  end

  @doc "Writes one manifest-declared setting, and answers with the plugin's row."
  @spec setting_set(String.t(), String.t(), term(), keyword()) :: {:ok, map()} | {:error, error()}
  def setting_set(name, key, value, opts \\ [])
      when is_binary(name) and is_binary(key) and is_list(opts) do
    with {:ok, text} <- setting_value(value) do
      write(name, opts, fn -> Config.set_plugin_setting(name, key, text) end)
    end
  end

  @doc """
  Registers one sign-in client, and answers with the client row.

  The client secret is not a parameter: it arrives through
  `secret.set oauth_client:<provider>`, and this refuses until it has. An
  absent `redirect_port` clears any override, which is what leaves the
  daemon's own default in force.

  `region` is required exactly where the row publishes a non-empty `regions`:
  it selects the audience the token exchange sends and the host every tool then
  calls, so a client without it could not sign in. A provider that publishes no
  regions is sent none, and a region on such a call is refused rather than
  stored, because nothing would ever read it back.
  """
  @spec oauth_client_set(String.t(), String.t(), pos_integer() | nil, String.t() | nil, keyword()) ::
          {:ok, map()} | {:error, error()}
  def oauth_client_set(provider, client_id, redirect_port, region, opts \\ [])
      when is_binary(provider) and is_binary(client_id) and is_list(opts) do
    with {:ok, providers} <- published_providers(opts),
         :ok <- known_provider(provider, providers),
         :ok <- region_offered(provider, region),
         {:ok, _config} <- store_oauth_client(provider, client_id, redirect_port, region) do
      {:ok, %{"oauth_client" => oauth_client(provider)}}
    end
  end

  @doc "Starts one catalog install. The consent that precedes it is the client's."
  @spec install_start(String.t(), keyword()) :: {:ok, map()} | {:error, error()}
  def install_start(name, opts \\ []) when is_binary(name) and is_list(opts) do
    start_job(:plugin_install, name, install_run(name, opts), opts)
  end

  @doc "Starts one health check, which runs the plugin's own live probe."
  @spec check_start(String.t(), keyword()) :: {:ok, map()} | {:error, error()}
  def check_start(name, opts \\ []) when is_binary(name) and is_list(opts) do
    start_job(:plugin_check, name, check_run(name, opts), opts)
  end

  @doc """
  The same check, answered to its caller rather than as a job: the browser
  page's. `{:error, sentence}` is the sentence the job's failure carries.
  """
  @spec check(String.t(), keyword()) :: :ok | {:error, String.t()}
  def check(name, opts \\ []) when is_binary(name) and is_list(opts) do
    case run_check(name, opts) do
      {:ok, _result} -> :ok
      {:error, {_code, sentence}} -> {:error, sentence}
    end
  end

  @doc """
  What the daemon's live table says of what it runs for `plugin`, whose own
  status is `status`: the status and the sentence its row leads with. `nil`
  where it runs nothing for the plugin.
  """
  @spec live(Plugin.t(), atom(), keyword()) :: %{status: atom(), sentence: String.t()} | nil
  def live(%Plugin{} = plugin, status, opts \\ []) when is_atom(status) and is_list(opts) do
    case live_entry(status, plugin, runtime_entries(opts), opts) do
      nil -> nil
      entry -> %{status: entry.status, sentence: Row.live_sentence(plugin, entry)}
    end
  end

  @doc """
  Starts one workspace discovery for a remote plugin.

  What it finds is republished on the plugin's row rather than in the job: a
  job result is flat scalars only, so the rows themselves cannot ride on it.
  """
  @spec workspaces_discover_start(String.t(), keyword()) :: {:ok, map()} | {:error, error()}
  def workspaces_discover_start(name, opts \\ []) when is_binary(name) and is_list(opts) do
    with {:ok, plugin} <- fetch_remote_plugin(name, opts) do
      start_job(:plugin_workspaces_discover, name, discover_run(plugin, opts), opts)
    end
  end

  @doc """
  Binds one remote plugin to one workspace under one access profile.

  Success means the replacement client reached ready, contract check included,
  not that a child process started.
  """
  @spec workspace_select_start(String.t(), map(), keyword()) :: {:ok, map()} | {:error, error()}
  def workspace_select_start(name, selection, opts \\ [])
      when is_binary(name) and is_map(selection) and is_list(opts) do
    with {:ok, plugin} <- fetch_remote_plugin(name, opts) do
      start_job(:plugin_workspace_select, name, select_run(plugin, selection, opts), opts)
    end
  end

  # --- listing ---

  defp project(overview, opts) do
    enabled = Config.enabled_plugins()
    runtime = runtime_entries(opts)
    discovered = Discovery.all(discovery_opts(opts))

    installed =
      overview.installed
      |> Enum.reject(&native_feature?(&1.name))
      |> Enum.map(&Row.installed(&1, context(&1, enabled, runtime, discovered, opts)))

    available =
      overview.available
      |> Enum.reject(&native_feature?(&1.name))
      |> Enum.map(&Row.available/1)

    rows = installed ++ available
    %{"plugins" => rows, "oauth_clients" => Enum.map(providers_of(rows), &oauth_client/1)}
  end

  defp context(plugin, enabled, runtime, discovered, opts) do
    {local, runtime_refusal} = Status.explain(plugin, Keyword.take(opts, [:probe]))
    live = live_entry(local, plugin, runtime, opts)

    %{
      enabled: enabled,
      status: if(live, do: live.status, else: local),
      runtime_refusal: runtime_refusal,
      live: live,
      workspaces: Map.get(discovered, plugin.name, [])
    }
  end

  # The local ladder answers whether the plugin can start; only once it says so
  # does the live table have anything to add, and what it adds is whether the
  # client is actually callable. Asking the table first would let a connection
  # that is merely open outrank a missing credential. A helper the plugin's own
  # setting switches off is not run, so what the table last held of it says
  # nothing.
  defp live_entry(:ready, plugin, runtime, opts) when is_map(runtime) do
    if Status.runtime_setting_satisfied?(plugin),
      do: Map.get(runtime, {:plugin, plugin.name}) || never_started(plugin, opts)
  end

  defp live_entry(_not_ready, _plugin, _runtime, _opts), do: nil

  # Only an engine that runs servers can have failed to start this one.
  defp never_started(%Plugin{runtime: runtime} = plugin, opts) do
    serving? = Keyword.get(opts, :serving?, &McpSupervisor.serving?/0)
    if is_map(runtime) and not McpSource.remote?(plugin) and serving?.(), do: @never_started
  end

  # A sign-in client is published only where a plugin needs one, which is the
  # daemon's own list rather than a table of every provider that exists.
  defp providers_of(rows) do
    rows
    |> Enum.map(&Map.get(&1, "auth_provider"))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp oauth_client(provider) do
    config = Config.oauth_provider(provider)

    %{
      "provider" => provider,
      "label" => provider_label(provider),
      "client_id" => Keyword.get(config, :client_id),
      "secret_present" => present?(Keyword.get(config, :client_secret)),
      "configured" =>
        present?(Keyword.get(config, :client_id)) and
          present?(Keyword.get(config, :client_secret)),
      "redirect_port" => redirect_port(Keyword.get(config, :redirect_port)),
      "region" => region(Keyword.get(config, :region)),
      "regions" => published_regions(provider)
    }
  end

  # The name a client heads its row with. A provider no OAuth registry defines
  # has only the id its manifest gave.
  defp provider_label(provider) do
    if provider in OAuthProviders.providers(),
      do: OAuthProviders.display_name(provider),
      else: provider
  end

  defp region(value) when is_binary(value), do: if(present?(value), do: value)
  defp region(_value), do: nil

  # The daemon's own region set, in the daemon's own words, so a client draws a
  # picker rather than carrying a table of its own that can go stale.
  defp published_regions(provider) do
    provider
    |> regions_of()
    |> Enum.map(fn region -> %{"id" => region.id, "label" => region.label} end)
  end

  # A provider no OAuth registry defines offers no regions. That is a state the
  # listing can reach, because the provider name comes from a plugin manifest.
  defp regions_of(provider) do
    if provider in OAuthProviders.providers(), do: OAuthProviders.regions(provider), else: []
  end

  defp redirect_port(port) when is_integer(port) and port > 0 and port <= 65_535, do: port
  defp redirect_port(_port), do: nil

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(_value), do: false

  defp native_feature?(name), do: name == SidecarInstaller.plugin_name()

  # --- write verbs ---

  defp write(name, opts, commit) do
    case commit.() do
      {:ok, _result} -> row_for(name, opts)
      :ok -> row_for(name, opts)
      {:error, reason} -> write_error(name, reason, opts)
    end
  end

  defp row_for(name, opts) do
    with {:ok, plugin} <- fetch_plugin(name, opts) do
      context =
        context(
          plugin,
          Config.enabled_plugins(),
          runtime_entries(opts),
          Discovery.all(discovery_opts(opts)),
          opts
        )

      {:ok, %{"plugin" => Row.installed(plugin, context)}}
    end
  end

  defp forget_credential(%Plugin{auth: %{type: :oauth2}, name: name}, opts) do
    logout = Keyword.get(opts, :logout, &PluginAuth.logout/1)
    logout.(name)
  end

  defp forget_credential(%Plugin{auth: %{type: :api_key}, name: name}, opts) do
    forget = Keyword.get(opts, :forget_secret, &PluginAuth.forget_secret/1)
    forget.(name)
  end

  defp forget_credential(%Plugin{}, _opts), do: {:error, :nothing_to_disconnect}

  defp setting_value(value) when is_binary(value) and byte_size(value) > 0 do
    if byte_size(value) <= @max_setting_bytes do
      {:ok, value}
    else
      {:error, {:invalid_params, "value", "This setting is at most 4096 bytes."}}
    end
  end

  defp setting_value(_value) do
    {:error, {:invalid_params, "value", "A plugin setting is text, and cannot be empty."}}
  end

  defp published_providers(opts) do
    with {:ok, %{"plugins" => rows}} <- list(opts), do: {:ok, providers_of(rows)}
  end

  defp known_provider(provider, providers) do
    if provider in providers do
      :ok
    else
      {:error, {:invalid_params, "provider", "No plugin on this Mac signs in through that."}}
    end
  end

  # A region on a call for a provider that publishes none would be written and
  # never read, so it is refused instead: the row said there was nothing to
  # choose. The set itself is validated by the one owner on the write path
  # below; this is only about what this method's own parameters may carry.
  defp region_offered(provider, region) do
    if regions_of(provider) == [] and present?(region) do
      {:error, {:invalid_params, "region", @no_region_sentence}}
    else
      :ok
    end
  end

  # The stored client secret and registered redirect URI are carried through
  # rather than re-sent: neither is a parameter of this call, and the one writer
  # replaces the provider block whole, so leaving either out would erase it.
  defp store_oauth_client(provider, client_id, redirect_port, region) do
    existing = Config.oauth_provider(provider)

    result =
      Config.set_oauth_provider(provider,
        client_type: "desktop_public_pkce",
        client_id: client_id,
        client_secret: Keyword.get(existing, :client_secret),
        redirect_host: Keyword.get(existing, :redirect_host),
        redirect_port: redirect_port,
        redirect_uri: Keyword.get(existing, :redirect_uri),
        region: region
      )

    case result do
      {:ok, config} -> {:ok, config}
      {:error, reason} -> oauth_error(provider, reason)
    end
  end

  defp oauth_error(_provider, {:missing_oauth_client_field, _named, :client_secret}) do
    {:error, {:invalid_params, "provider", "Add this provider's client secret first."}}
  end

  defp oauth_error(_provider, {:missing_oauth_client_field, _named, :client_id}) do
    {:error, {:invalid_params, "client_id", "A sign-in client needs its identifier."}}
  end

  # The region set has one owner, so its two refusals are rendered here rather
  # than re-derived: an unchosen region and an unoffered one have different
  # fixes and must not wear one sentence.
  defp oauth_error(_provider, {:missing_oauth_region, _named}) do
    {:error, {:invalid_params, "region", "Choose the account's region for this sign-in client."}}
  end

  defp oauth_error(_provider, {:invalid_oauth_region, _named, _region}) do
    {:error, {:invalid_params, "region", "That is not a region this provider offers."}}
  end

  defp oauth_error(provider, reason), do: write_error(provider, reason, [])

  defp write_error(name, {:unknown_plugin, _name}, opts) do
    Logger.info("management plugins: no installed plugin named #{name}")
    absent_plugin(name, opts)
  end

  defp write_error(_name, {:external_change, sections}, _opts),
    do: {:error, {:external_change, sections}}

  defp write_error(_name, {:config_unreadable, sentence}, _opts),
    do: {:error, {:config_unreadable, sentence}}

  defp write_error(_name, {:unknown_config_key, _key}, _opts),
    do: {:error, {:invalid_params, "key", "This plugin declares no setting by that name."}}

  defp write_error(_name, {:blank_config_value, _key}, _opts),
    do: {:error, {:invalid_params, "value", "This setting cannot be empty."}}

  defp write_error(_name, {:invalid_config_value, _key, :boolean}, _opts),
    do: {:error, {:invalid_params, "value", "This setting is a switch: send true or false."}}

  defp write_error(_name, :nothing_to_disconnect, _opts),
    do: {:error, {:invalid_params, "name", "This plugin holds no credential to forget."}}

  defp write_error(_name, {:not_api_key_plugin, _named}, _opts),
    do: {:error, {:invalid_params, "name", "This plugin holds no token to forget."}}

  defp write_error(name, reason, _opts),
    do: refuse("the write for #{name} was refused", reason)

  # --- jobs ---

  defp start_job(kind, name, run, opts) do
    started = Jobs.start(kind, Keyword.merge(jobs_opts(opts), name: name, run: run))

    case started do
      {:ok, view} -> {:ok, view}
      {:error, :busy} -> {:error, {:busy, Atom.to_string(kind)}}
    end
  end

  defp install_run(name, opts) do
    install = Keyword.get(opts, :install, &Installer.run_install/2)
    install_opts = dist_opts(opts)

    fn _job_id, report ->
      report.({:phase, "downloading"})
      finish_install(name, install.(name, install_opts), opts)
    end
  end

  defp finish_install(name, {:ok, _outcome}, opts) do
    :ok = Keyword.get(opts, :installed, &Runtime.installed/1).(name)
    {:ok, %{"name" => name, "installed" => true}}
  end

  defp finish_install(_name, {:error, reason}, _opts),
    do: {:error, {:unavailable, install_sentence(reason)}}

  defp check_run(name, opts) do
    fn _job_id, report ->
      report.({:phase, "probing"})
      run_check(name, opts)
    end
  end

  defp run_check(name, opts) do
    case Registry.find(name) do
      {:ok, plugin} -> check_plugin(plugin, opts)
      :error -> {:error, {:refused, "No installed plugin has that name."}}
      {:error, reason} -> {:error, check_failure(name, reason)}
    end
  end

  # The plugin's own health check, then what the daemon runs for it.
  defp check_plugin(%Plugin{name: name} = plugin, opts) do
    check = Keyword.get(opts, :check, &Health.check/2)

    with {:ok, result} <- check.(name, full?: true),
         :ok <- Connection.settle(plugin, opts) do
      {:ok,
       %{
         "name" => name,
         "status" => Atom.to_string(result.status),
         "live_probe" => Map.get(result, :live_probe?, false)
       }}
    else
      {:error, {:ended, entry}} -> {:error, {:unavailable, Row.live_sentence(plugin, entry)}}
      {:error, reason} -> {:error, check_failure(name, reason)}
    end
  end

  defp check_failure(name, {:not_ready, status}),
    do: {:refused, Row.check_sentence(status, name)}

  defp check_failure(_name, :starting), do: {:unavailable, "It is still starting."}

  defp check_failure(_name, :turned_off),
    do: {:unavailable, "It was turned off during the check."}

  defp check_failure(_name, :not_started),
    do: {:unavailable, "Fermix could not start it. See the daemon log."}

  # A reason that gets this far is the probe's own internal term: it names files
  # on the operator's disk, so it goes to the daemon log and the sentence a
  # client renders stays fixed.
  defp check_failure(_name, reason) do
    Logger.error("management plugins: the check did not finish: #{Redaction.format(reason)}")
    {:unavailable, "The check did not finish. See the daemon log."}
  end

  defp discover_run(plugin, opts) do
    discover = Keyword.get(opts, :discover, &RemoteSetup.discover_workspaces/2)
    remote = Keyword.get(opts, :remote_opts, [])
    record = discovery_opts(opts)

    fn _job_id, report ->
      report.({:phase, "listing"})
      finish_discovery(plugin.name, discover.(plugin, remote), record)
    end
  end

  defp finish_discovery(name, {:ok, workspaces}, record) do
    :ok = Discovery.record(name, workspaces, record)
    {:ok, %{"name" => name, "found" => length(workspaces)}}
  end

  defp finish_discovery(_name, {:error, reason}, _record),
    do: {:error, {:unavailable, remote_sentence("The workspaces could not be listed", reason)}}

  defp select_run(plugin, selection, opts) do
    select = Keyword.get(opts, :select, &RemoteSetup.select_workspace/2)
    remote = Keyword.get(opts, :remote_opts, [])

    chosen = [
      access_profile: Map.get(selection, "profile"),
      workspace_id: Map.get(selection, "workspace_id"),
      workspace_label: Map.get(selection, "label")
    ]

    fn _job_id, report ->
      report.({:phase, "binding"})
      finish_selection(plugin.name, select.(plugin, chosen ++ remote))
    end
  end

  defp finish_selection(name, :ok), do: {:ok, %{"name" => name, "bound" => true}}

  defp finish_selection(_name, {:error, {:invalid_access_profile, _named, _profile}}),
    do: {:error, {:refused, "This plugin does not offer that access level."}}

  defp finish_selection(_name, {:error, {:invalid_workspace_id, _detail}}),
    do: {:error, {:refused, "That workspace identifier is not one this plugin can use."}}

  defp finish_selection(_name, {:error, {:invalid_workspace_label, _detail}}),
    do: {:error, {:refused, "That workspace name is not one this plugin can use."}}

  defp finish_selection(_name, {:error, reason}),
    do: {:error, {:unavailable, remote_sentence("The workspace could not be bound", reason)}}

  # --- sentences ---

  defp install_sentence({:bundled_plugin, _name}),
    do: "This plugin ships inside Fermix and is already installed."

  defp install_sentence({:unknown_plugin, _name}),
    do: "This daemon's catalog carries no plugin by that name."

  defp install_sentence({:version_not_found, _name, _version}),
    do: "This plugin has no installable version yet."

  defp install_sentence({:yanked, _name, _version}),
    do: "The published version of this plugin was withdrawn."

  defp install_sentence({:incompatible, _reason}),
    do: "This build of Fermix cannot run it."

  defp install_sentence({:missing_host_runtime, kind, _min_version}),
    do: "It needs #{kind} on this Mac, and it was not found on the daemon's PATH."

  defp install_sentence({:host_runtime_too_old, kind, path, _found, _min_version}),
    do: "It needs a newer #{kind} than the one at `#{path}`."

  defp install_sentence({:host_runtime_failed, kind, path, _reason}),
    do: "It needs #{kind}, and the one at `#{path}` failed its version check."

  defp install_sentence({:verification_failed, :cosign_not_installed}) do
    "Fermix could not check the download's signature: it needs `cosign` for that, " <>
      "and it is not on the daemon's PATH."
  end

  defp install_sentence({:verification_failed, {:cosign_timeout, _ms}}),
    do: "Fermix could not check the download's signature in time. Try again."

  # `cosign` itself could not be run: it never looked at the signature.
  defp install_sentence({:verification_failed, {:cosign_failed, -1, reason}}),
    do: remote_sentence("Fermix could not run `cosign` to check the download's signature", reason)

  defp install_sentence({:verification_failed, _reason}),
    do: "The download did not match the signature it was published with."

  defp install_sentence({:sha256_mismatch, _detail}),
    do: "The download did not match the checksum it was published with."

  defp install_sentence({:no_build_for_target, _target}),
    do: "This plugin has no build for this Mac."

  defp install_sentence({:host_unsupported, _reason}),
    do: "This daemon does not know how to install for this machine."

  defp install_sentence({:tree_missing, _root}),
    do: "The downloaded files were gone before they could be checked."

  defp install_sentence({:unsafe_member, _kind, _entry}),
    do: "The download holds a file that is not safe to unpack."

  defp install_sentence({boundary, _entry})
       when boundary in [:content_boundary_violation, :remote_content_boundary_violation],
       do: "The download holds files this plugin is not allowed to ship."

  defp install_sentence({:remote_executable_file, _path}),
    do: "This hosted plugin ships a program, which it is not allowed to do."

  defp install_sentence({mismatch, _found, _asked})
       when mismatch in [:manifest_name_mismatch, :manifest_version_mismatch],
       do: "The download does not describe the plugin that was asked for."

  defp install_sentence(manifest)
       when manifest in [:manifest_not_object, :manifest_invalid_json, :manifest_missing],
       do: "The download has no readable plugin description."

  defp install_sentence({:reserved_name, name}), do: Registry.reserved_name_sentence(name)

  defp install_sentence(:lock_unavailable),
    do: "Another plugin operation is using the plugin store."

  # The residue. Everything above is a refusal this daemon can explain; what is
  # left is the installer's internal term, which carries the operator's own
  # paths and the archive's own bytes. It goes to the daemon log, never to the
  # wire and never to the job bookend that carries the sentence.
  defp install_sentence(reason) do
    Logger.error("management plugins: the install did not finish: #{Redaction.format(reason)}")
    "The install did not finish. See the daemon log."
  end

  # Neither classified nor rendered: `RuntimeStatus.classify/1` answers
  # `:remote_unreachable` for every reason it does not recognise, so rendering
  # through it would put one word on a dozen different failures, and the reason
  # itself is an internal term. The daemon log keeps it; the sentence names the
  # half of the operation that failed.
  defp remote_sentence(what, reason) do
    Logger.error("management plugins: #{what}: #{Redaction.format(reason)}")
    "#{what}. See the daemon log."
  end

  # --- plumbing ---

  defp fetch_plugin(name, opts) do
    case Registry.find(name) do
      {:ok, plugin} -> {:ok, plugin}
      :error -> absent_plugin(name, opts)
      {:error, reason} -> refuse("the plugin registry could not be read", reason)
    end
  end

  # Two different states wearing one word. A name the catalog carries is one the
  # operator picked off the list this daemon published, so telling them it does
  # not exist sends them hunting for a typo instead of pressing Install.
  defp absent_plugin(name, opts) do
    case Catalog.overview(dist_opts(opts)) do
      {:ok, overview} -> {:error, {:invalid_params, "name", absent_sentence(name, overview)}}
      {:error, reason} -> refuse("the plugin catalog could not be read", reason)
    end
  end

  defp absent_sentence(name, %{available: available}) do
    if Enum.any?(available, &(&1.name == name)) do
      "Install this plugin before using it."
    else
      "This daemon has no plugin by that name."
    end
  end

  defp fetch_remote_plugin(name, opts) do
    with {:ok, plugin} <- fetch_plugin(name, opts), do: require_workspaces(plugin)
  end

  defp require_workspaces(%Plugin{resource_scope: scope} = plugin) when is_map(scope),
    do: {:ok, plugin}

  defp require_workspaces(%Plugin{}),
    do: {:error, {:invalid_params, "name", "This plugin does not bind to a workspace."}}

  defp runtime_entries(opts) do
    Keyword.get(opts, :runtime_entries, &default_runtime_entries/0).()
  end

  # The live table lives in the daemon's own memory. A tree-less verb has no
  # table (`nil`), which says nothing of a helper; a daemon's table without an
  # entry says that it did not start it.
  defp default_runtime_entries do
    case Process.whereis(RuntimeStatus) do
      nil -> nil
      _pid -> RuntimeStatus.list(RuntimeStatus)
    end
  end

  defp dist_opts(opts), do: Keyword.get(opts, :dist_opts, [])
  defp discovery_opts(opts), do: Keyword.take(opts, [:discovery])
  defp jobs_opts(opts), do: Keyword.get(opts, :jobs, [])

  defp refuse(what, reason) do
    Logger.error("management plugins: #{what}: #{Redaction.format(reason)}")
    {:error, {:unavailable, "plugins"}}
  end
end
