defmodule FermixCore.Browser.CDP.Backend do
  @moduledoc """
  The browser surface over the Chrome DevTools protocol: a managed Chrome this
  backend launches, a Chrome somebody else started (`cdp_url`), or one tab of
  the person's own browser that the extension hands over (`attached_tab`).

  Everything here is CDP's: the runtime (launch, reattach, the launch-failure
  cooldown, the connection and its transport), the targets and the sessions
  attached to them, the ref maps a snapshot leaves behind, the observation
  marks, the served-from watch and the name lookups the read gate asks, the
  console, dialog and download buffers fed by CDP events, and the object group
  a WebMCP call opens. `ProfileServer` threads the state and asks for one
  operation at a time (`FermixCore.Browser.Backend`).

  Tabs are bounded: each `open` spawns a new CDP target, so without a cap a
  long session would accumulate tabs (they outlive any single action) and grow
  Chrome's memory unbounded. `enforce_tab_cap/1` closes the oldest tabs other
  than the caller's current one back to `max_tabs` after each `open`, counting
  every conversation's tabs, where the tabs are Fermix's (`tab_cap`) — a
  user-attached Chrome's own tabs are never closed.

  Tabs are per conversation inside a shared browser. One profile serves every
  conversation of its scope (all the owner's), so the tab a call without
  `target` acts on is its own conversation's (`Scope.tab_affinity/1`, the
  context's `:tab_affinity`): the last tab it opened or focused that is still
  open. A conversation with none is handed no other conversation's tab: its
  `navigate` opens a tab of its own, and anything else is told to `open` one
  (`no_tab`). The one exception is a browser holding a single tab nobody
  opened (Chrome's first blank tab, the one page of a browser it attached to),
  which the first conversation to need a tab takes. `target` still names any
  tab in the browser, `tabs` lists them all and marks the caller's
  (`this_conversation`), and a granted tab is the whole tab set, so every call
  acts in it.
  """

  @behaviour FermixCore.Browser.Backend

  alias FermixCore.Browser.Bridge.Grants
  alias FermixCore.Browser.Capabilities
  alias FermixCore.Browser.CDP.Connection
  alias FermixCore.Browser.CDP.ExtensionTransport
  alias FermixCore.Browser.ChromeLauncher
  alias FermixCore.Browser.Config
  alias FermixCore.Browser.Error
  alias FermixCore.Browser.Policy
  alias FermixCore.Browser.Snapshot
  alias FermixCore.Browser.Upload
  alias FermixCore.Net.Guard
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Trace

  require Logger

  @page_types ~w(page webview)
  # The `act` kinds that can restructure the page enough to be worth a look
  # afterwards. `fill`, `type` and `hover` are absent on purpose: filling rarely
  # changes structure, and five fills must not mean five snapshots. `press` is
  # decided by its key, at its own call site.
  @observing_kinds ~w(click submit)
  @fill_form_shape "fill_form requires `fields`: a non-empty list of objects with `ref` and " <>
                     "`text`, the fields of one form taken from one snapshot."
  @observe_shape "`observe` must be true or false. Leave it out to get the page back with the " <>
                   "tab; pass false for a page you are only going to screenshot, print or drive " <>
                   "through its own webmcp tools."
  # The document every tab `open` creates starts on, and is navigated from
  # (`create_tab/3`).
  @initial_document "about:blank"
  # `download` starts nothing, so a wait that ends empty is most often a
  # download nobody started; the sentence names the move that starts one.
  @download_timeout "No download finished in time. `download` starts nothing: it collects a " <>
                      "file an `act` click on a link or button, or a `navigate` to the file, " <>
                      "already started. Start it that way, or call again with a longer " <>
                      "`timeout_ms` if a large file is still arriving."

  @impl true
  def init(opts) when is_list(opts) do
    profile = Keyword.fetch!(opts, :profile)

    %{
      owner_key: Keyword.fetch!(opts, :owner_key),
      profile_name: Keyword.fetch!(opts, :profile_name),
      profile: profile,
      # What this profile's browser can be asked to do, resolved once: the mode
      # never changes for the life of the server (§3.3).
      caps: Capabilities.for_mode(Map.get(profile, :mode)),
      config: Keyword.fetch!(opts, :config),
      launcher: Keyword.get(opts, :launcher, ChromeLauncher),
      grants: Keyword.get(opts, :grants, Grants),
      conn_mod: Keyword.get(opts, :connection, transport_for(profile)),
      resolver: Keyword.get_lazy(opts, :resolver, &default_resolver/0),
      # Why the granted tab went away, so the next request says what happened
      # rather than asking for a click that was already made.
      detached: nil,
      # The clock the launch cooldown and an observation's budget and rest are
      # read on, and the sleep between an observation's polls, so a test can
      # count them in polls instead of timing them.
      now_fn: Keyword.get(opts, :now_fn, fn -> System.monotonic_time(:millisecond) end),
      sleep_fn: Keyword.get(opts, :sleep_fn, &Process.sleep/1),
      runtime: nil,
      targets: %{},
      # Which tabs are whose (see the moduledoc): per conversation, its tabs, the
      # last opened or focused first; per tab, the conversation that opened it.
      # `affinity` is the conversation of the request being served, set as each
      # one starts: `ProfileServer` serves one request at a time.
      recent: %{},
      tab_owner: %{},
      affinity: nil,
      tab_order: [],
      ref_maps: %{},
      # Per tab, what the model was last shown: the options that snapshot was
      # taken with, a hash of its text, and the document a look must not stop on
      # (only a navigation's own fresh mark carries one). A later observation
      # reuses the options so the comparison is like for like; a tab with no
      # entry is a tab that never asked to see the page, which is why `act`
      # leaves it alone (§3.1) and `open`/`navigate` bring a mark of their own
      # (§3.6).
      observations: %{},
      # Per host, what the address checks' lookup answered, for the life of the
      # runtime (`lookup/2`).
      resolved: %{},
      # Per watched tab, its main frame and the address each of its documents
      # was served from (`watch_network/3`).
      served_from: %{},
      console: [],
      dialogs: [],
      downloads: %{},
      reported_downloads: MapSet.new(),
      launch_failures: 0,
      cooldown_until: nil
    }
  end

  defp transport_for(%{mode: :attached_tab}), do: ExtensionTransport
  defp transport_for(_profile), do: Connection

  # `Net.Guard`'s resolver, bounded by the browser's own lookup budget.
  # config/test.exs pins `:browser_resolver` so no suite reaches a real
  # nameserver; a test that needs answers passes `:resolver` itself.
  defp default_resolver do
    timeout = Config.address_limits().lookup_timeout_ms
    Application.get_env(:fermix_core, :browser_resolver, &Guard.resolve(&1, timeout))
  end

  @impl true
  def status(state) do
    %{
      "running" => running?(state),
      "headless" => runtime_field(state, :headless),
      "cdp_port" => runtime_field(state, :port),
      "reused" => runtime_field(state, :reused) == true,
      "tabs" => map_size(state.targets)
    }
  end

  @impl true
  def start(context, state), do: ensure_running(state, context)

  @impl true
  def stop(state), do: stop_runtime(state)

  @impl true
  def console_buffer(state), do: state.console

  @impl true
  def handle_message({:cdp_event, method, event}, state), do: record_event(method, event, state)

  # The person took the granted tab back (or closed it, or dismissed Chrome's
  # debugging bar). The transport exits right behind this message; recording the
  # reason first is what lets the next request say which of those happened.
  def handle_message({:cdp_detached, reason}, state),
    do: %{stop_runtime(state) | detached: reason}

  def handle_message({_port, {:data, _data}}, state), do: state

  def handle_message({_port, {:exit_status, status}}, state) do
    %{stop_runtime(state) | console: crash_entry(status, state)}
  end

  def handle_message({:EXIT, pid, _reason}, %{runtime: %{connection: pid}} = state) do
    Logger.debug("browser: CDP connection exited for profile #{state.profile_name}")
    stop_runtime(state)
  end

  def handle_message({:EXIT, _from, _reason}, state), do: state

  @impl true
  def open(args, context, state) do
    with {:ok, uri, state} <- navigation_verdict(args["url"], state),
         {:ok, mark} <- fresh_mark(args, leaving_document(uri), state) do
      with_running(state, context, fn s -> finish(create_tab(uri, mark, s), s) end)
    else
      {:error, error, state} -> {:error, error, state}
      {:error, error} -> {:error, error, state}
    end
  end

  @impl true
  def navigate(args, context, state) do
    # Nothing to leave: `Page.navigate` answers on the commit, so the document
    # the look polls is already the one the request landed on.
    with {:ok, uri, state} <- navigation_verdict(args["url"], state),
         {:ok, mark} <- fresh_mark(args, nil, state) do
      with_running(state, context, fn s -> finish(navigate_chain(uri, args, mark, s), s) end)
    else
      {:error, error, state} -> {:error, error, state}
      {:error, error} -> {:error, error, state}
    end
  end

  @impl true
  def snapshot(args, context, state) do
    case Config.snapshot_options(args, state.config) do
      {:ok, opts} ->
        with_running(state, context, fn s -> finish(snapshot_chain(opts, args, s), s) end)

      {:error, error} ->
        {:error, error, state}
    end
  end

  # The tab set never changes in attached mode — there is one tab — but its url
  # and title do. The cached pair is what the page looked like when the person
  # clicked the extension, so it is read live and through the same verdict every
  # other read faces: a blocked or unreadable page yields the tab id and the
  # verdict, never its address or its title.
  @impl true
  def tabs(_args, context, %{caps: %{target_discovery: false}} = state) do
    with_running(state, context, fn s -> finish(granted_tab_row(s), s) end)
  end

  def tabs(_args, context, state) do
    with_running(state, context, fn s ->
      case refresh_targets(s) do
        {:ok, s} -> {:ok, %{"ok" => true, "tabs" => tab_values(s)}, s}
        {:error, error} -> {:error, error, s}
      end
    end)
  end

  @impl true
  def focus(args, context, state), do: advanced("focus", args, context, state)

  @impl true
  def close(args, context, state), do: advanced("close", args, context, state)

  @impl true
  def screenshot(args, context, state), do: advanced("screenshot", args, context, state)

  @impl true
  def pdf(args, context, state), do: advanced("pdf", args, context, state)

  @impl true
  def console(args, context, state), do: advanced("console", args, context, state)

  @impl true
  def dialog(args, context, state), do: advanced("dialog", args, context, state)

  @impl true
  def cookies(args, context, state), do: advanced("cookies", args, context, state)

  @impl true
  def storage(args, context, state), do: advanced("storage", args, context, state)

  @impl true
  def upload(args, context, state), do: advanced("upload", args, context, state)

  @impl true
  def download(args, context, state), do: advanced("download", args, context, state)

  @impl true
  def act(args, context, state), do: advanced("act", args, context, state)

  @impl true
  def webmcp(args, context, state), do: advanced("webmcp", args, context, state)

  defp advanced(action, args, context, state) do
    with_running(state, context, fn s -> finish(run_advanced(action, args, s), s) end)
  end

  defp with_running(state, context, fun) do
    state = %{state | affinity: Map.get(context, :tab_affinity)}

    case ensure_running(state, context) do
      {:ok, state} -> fun.(state)
      {:error, error, state} -> {:error, error, state}
    end
  end

  defp finish({:ok, result, state}, _fallback), do: {:ok, result, state}
  # An error that carries state has already consumed something the caller must
  # not see twice — the download waiter marks a capped download reported, so
  # discarding its state would replay the same refusal on every later wait.
  defp finish({:error, %Error{} = error, state}, _fallback), do: {:error, error, state}
  defp finish({:error, %Error{} = error}, fallback), do: {:error, error, fallback}

  defp ensure_running(%{runtime: %{connection: pid}} = state, _context) when is_pid(pid) do
    {:ok, state}
  end

  # A tab this server BOUND and then lost is answered before anything else can be
  # claimed. Without this, a second grant appearing anywhere — another browser,
  # another tab — would be bound by the very next request and the conversation
  # would carry on in a different page having been told nothing. The reason is
  # cleared as the refusal is delivered, so the step after it may claim afresh.
  defp ensure_running(%{profile: %{mode: :attached_tab}, detached: reason} = state, _context)
       when not is_nil(reason) do
    {:error, Error.new("attached_tab_detached", detached_sentence(reason)),
     %{state | detached: nil}}
  end

  # A granted tab is not launched and cannot be re-attached to by probing the
  # process list, so it skips both: there is nothing here that repeated failures
  # would be right to cool down, and "click the extension" must stay the answer
  # however many times it is asked.
  defp ensure_running(%{profile: %{mode: :attached_tab}} = state, context) do
    case start_runtime(state) do
      {:ok, state} ->
        emit(context, "browser_attach_tab", state, %{})
        {:ok, state}

      {:error, error} ->
        {:error, error, state}
    end
  end

  # Re-attach to an already-running managed Chrome for this profile before
  # considering a spawn. This is what prevents the "Opening in existing browser
  # session" failure: a leftover Chrome (daemon restart, prior crash, hard kill)
  # holds the user-data-dir, so spawning a second one fails — reuse it instead.
  # Reuse bypasses the cooldown gate (it is not a spawn) and clears any cooldown.
  #
  # cooldown_until is nil when there is no active cooldown. A plain 0 sentinel
  # would be wrong because System.monotonic_time can be negative, which would
  # make `now < 0` look like an active cooldown before any failure.
  defp ensure_running(state, context) do
    case reattach(state, context) do
      {:ok, state} -> {:ok, state}
      :none -> launch_or_cooldown(state, context)
    end
  end

  defp reattach(state, context) do
    with {:ok, runtime} <-
           state.launcher.attach(state.config, state.profile, state.owner_key, state.profile_name),
         {:ok, state} <- finish_runtime(runtime, state) do
      emit(context, "browser_attach_existing", state, %{"cdp_port" => runtime.port})
      {:ok, %{state | launch_failures: 0, cooldown_until: nil}}
    else
      _other -> :none
    end
  end

  defp launch_or_cooldown(state, context) do
    now = state.now_fn.()

    if cooling_down?(state, now) do
      {:error, cooldown_error(state, now), state}
    else
      launch(state, context, now)
    end
  end

  defp cooling_down?(%{cooldown_until: until}, now), do: is_integer(until) and now < until

  defp launch(state, context, now) do
    emit(context, "browser_launch_start", state, %{})

    case start_runtime(state) do
      {:ok, state} ->
        emit(context, "browser_launch_ready", state, %{})
        {:ok, %{state | launch_failures: 0, cooldown_until: nil}}

      {:error, error} ->
        state = register_failure(state, now)

        emit(
          context,
          failure_event(state, now),
          state,
          Map.put(error.details, "error", error.code)
        )

        {:error, error, state}
    end
  end

  defp register_failure(state, now) do
    failures = state.launch_failures + 1
    config = state.config

    cooldown_until =
      if failures >= config.start_failure_threshold do
        now + cooldown_ms(failures, config)
      else
        nil
      end

    %{state | launch_failures: failures, cooldown_until: cooldown_until}
  end

  defp cooldown_ms(failures, config) do
    extra = failures - config.start_failure_threshold
    min(config.start_cooldown_ms * Integer.pow(2, extra), config.start_cooldown_max_ms)
  end

  defp failure_event(state, now),
    do:
      if(cooling_down?(state, now), do: "browser_launch_cooldown", else: "browser_launch_failed")

  defp cooldown_error(state, now) do
    Error.new(
      "browser_cooldown",
      "Browser launch is cooling down after repeated failures",
      %{"retry_in_ms" => state.cooldown_until - now}
    )
  end

  # The grant IS the runtime: there is no process to spawn and no port to wait
  # for, only a tab the person has already handed over. Claiming it here is what
  # makes it this conversation's for as long as this server lives.
  defp start_runtime(%{profile: %{mode: :attached_tab}} = state) do
    case claim_grant(state) do
      {:ok, grant} ->
        runtime = %{
          ws_url: "bridge:#{grant.tab_id}",
          grant: grant,
          headless: false,
          port: nil,
          os_pid: nil
        }

        finish_runtime(runtime, seed_granted_tab(state, grant))

      {:error, :no_grant} ->
        {:error, no_grant_error()}

      {:error, :bridge_unavailable} ->
        {:error, bridge_unavailable_error()}
    end
  end

  defp start_runtime(%{profile: %{mode: :managed}} = state) do
    case state.launcher.start(state.config, state.profile, state.owner_key, state.profile_name) do
      {:ok, runtime} -> finish_runtime(runtime, state)
      {:error, %Error{} = error} -> {:error, error}
    end
  end

  defp start_runtime(%{profile: %{cdp_url: url}} = state) when is_binary(url) do
    finish_runtime(%{ws_url: url, headless: nil, port: nil, os_pid: nil}, state)
  end

  defp start_runtime(_state) do
    {:error, Error.new("profile_unavailable", "Profile requires a configured CDP URL")}
  end

  # The grants table lives in the daemon's browser tree and nowhere else, so a
  # tree without it — a source boot, a test tree, any process that is not the
  # daemon — must answer a sentence rather than take this server and its caller
  # down with an exit. A gate has to work in every world it can be reached from.
  defp claim_grant(state) do
    Grants.claim(state.grants, state.owner_key)
  catch
    :exit, {:noproc, _call} -> {:error, :bridge_unavailable}
    :exit, {:normal, _call} -> {:error, :bridge_unavailable}
  end

  # Connect to the just-spawned (or attached) browser and finish setup. If any
  # step after a managed launch fails, tear the runtime down HERE — the with
  # chain's local state would otherwise be discarded with Chrome still alive,
  # orphaning the process and leaking the CDP port.
  defp finish_runtime(runtime, state) do
    case connect(runtime, state) do
      {:ok, connection} ->
        ready = %{state | runtime: Map.put(runtime, :connection, connection)}

        case configure_and_refresh(ready) do
          {:ok, ready} ->
            {:ok, ready}

          {:error, error} ->
            teardown_runtime(ready.runtime, state)
            {:error, error}
        end

      {:error, error} ->
        teardown_runtime(runtime, state)
        {:error, error}
    end
  end

  defp configure_and_refresh(state) do
    with {:ok, state} <- configure_downloads(state),
         {:ok, state} <- refresh_targets(state) do
      {:ok, state}
    end
  end

  # The one tab the person granted, seeded as this profile's whole tab set: the
  # extension's debugger answers no `Target` domain, so there is nothing to
  # enumerate and nothing to choose between.
  defp seed_granted_tab(state, grant) do
    target_id = "extension-tab-#{grant.tab_id}"
    id = tab_id(target_id)

    tab = %{
      id: id,
      target_id: target_id,
      session_id: nil,
      url: grant.url,
      title: grant.title,
      type: "page"
    }

    %{state | targets: %{id => tab}, tab_order: [id], detached: nil}
  end

  defp no_grant_error do
    Error.new(
      "attached_tab_not_granted",
      "No browser tab is granted yet. Click the Fermix extension on the tab you want me to " <>
        "work in, then ask again."
    )
  end

  defp bridge_unavailable_error do
    Error.new(
      "browser_bridge_unavailable",
      "The browser bridge is not running here, so no tab can be handed over. Use the managed " <>
        "browser profile instead."
    )
  end

  defp detached_sentence("tab_closed") do
    "That tab is closed, so the grant went with it. Click the Fermix extension on another " <>
      "tab when you want me to work in one."
  end

  defp detached_sentence("debugger_detached") do
    "Chrome's debugging bar was dismissed on that tab, so I am no longer attached to it. " <>
      "Click the Fermix extension on the tab again to hand it back."
  end

  defp detached_sentence("devtools_opened") do
    "DevTools took the debugger on that tab, so I lost it. Close DevTools and click the " <>
      "Fermix extension on the tab again."
  end

  defp detached_sentence("bridge_closed") do
    "The browser extension disconnected, so the granted tab is gone. Check the browser is " <>
      "running, then click the Fermix extension on the tab again."
  end

  defp detached_sentence(_reason) do
    "You took that tab back, so I am no longer attached to it. Click the Fermix extension " <>
      "on the tab you want me to work in, then ask again."
  end

  # Reap a partially-started runtime: close the CDP connection (if any) and kill
  # the spawned Chrome via the launcher (a no-op for attach-only profiles whose
  # os_pid/port_ref are nil, so a user's own Chrome is never killed).
  defp teardown_runtime(runtime, state) do
    close_connection(runtime, state.conn_mod)
    state.launcher.stop(runtime, state.config)
    :ok
  end

  # `:grants` and `:grant` are only read by `ExtensionTransport`, and `Connection`
  # ignores them: one options list, so a transport swapped in here needs no
  # second call site.
  defp connect(runtime, state) do
    opts = [
      owner: self(),
      keepalive_ms: state.config.cdp_keepalive_ms,
      grants: state.grants,
      grant: Map.get(runtime, :grant)
    ]

    case state.conn_mod.start_link(runtime.ws_url, opts) do
      {:ok, pid} ->
        {:ok, pid}

      {:error, reason} ->
        {:error,
         Error.new(
           "cdp_connect_failed",
           "Could not connect to the browser CDP endpoint: #{inspect(reason)}"
         )}
    end
  end

  # A new tab is created on the empty document and navigated from there, never
  # created ON the url: Chrome starts loading a target the moment it exists,
  # before anything can attach to it, so the served-from watch
  # (`watch_network/3`) would miss the very document the model asked for.
  # Navigating it is `navigate`'s own path, committed-URL check included.
  defp create_tab(uri, mark, state) do
    params = %{url: @initial_document}

    with {:ok, %{"targetId" => target_id}} <- command(state, "Target.createTarget", params) do
      tab = new_tab(target_id)

      case load_new_tab(tab, uri, mark, state) do
        {:ok, result, state} -> capped(result, claim(state, tab.id))
        failed -> abandon_new_tab(tab, state, failed)
      end
    end
  end

  # The look has run by now, so its state is kept even when the trim fails.
  defp capped(result, state) do
    case enforce_tab_cap(state) do
      {:ok, state} -> {:ok, result, state}
      {:error, %Error{} = error} -> {:error, error, state}
    end
  end

  # A tab this `open` made and could not load is closed again rather than left
  # behind blank, where no listing shows it (`selectable_targets/1`). The answer
  # is the load's own error, over the state from before the tab existed.
  defp abandon_new_tab(tab, state, failed) do
    case command(state, "Target.closeTarget", %{targetId: tab.target_id}) do
      {:ok, _result} ->
        :ok

      {:error, error} ->
        Logger.warning(
          "browser: could not close #{tab.id} after its open failed: #{inspect(error)}"
        )
    end

    {:error, load_error(failed)}
  end

  defp load_error({:error, %Error{} = error}), do: error
  defp load_error({:error, %Error{} = error, _state}), do: error

  # The tab `Target.createTarget` just made, before a refresh lists it: while
  # another page is open, a blank tab is exactly what `selectable_targets/1`
  # leaves out.
  defp new_tab(target_id) do
    {_id, tab} = target_entry(%{"targetId" => target_id, "url" => @initial_document})
    tab
  end

  defp load_new_tab(tab, uri, mark, state) do
    if URI.to_string(uri) == @initial_document,
      do: open_blank(tab, mark, state),
      else: navigate_tab(tab, uri, mark, state)
  end

  # Nothing to navigate: the new tab is already on the page that was asked for.
  defp open_blank(tab, mark, state) do
    with {:ok, state} <- refresh_targets(state),
         {:ok, tab, state} <- resolve_tab(tab.id, state) do
      observe_navigation(tab_result(tab), tab, state, mark)
    end
  end

  # Keep a managed Chrome from accumulating tabs across a session: after an
  # `open` pushes the live count past `max_tabs`, close the oldest tabs back to
  # the cap, every conversation's counted, sparing only the caller's current
  # one (the tab it just opened). Sparing every conversation's would let each
  # finished job run keep a tab for the life of the browser. Only a browser
  # whose tabs are Fermix's (`tab_cap`) — a user-attached Chrome (cdp_url
  # profile) keeps all of its own tabs.
  defp enforce_tab_cap(state) do
    cap = state.config.max_tabs
    excess = map_size(state.targets) - cap

    if state.caps.tab_cap and excess > 0 do
      evict_oldest_tabs(state, excess)
    else
      {:ok, state}
    end
  end

  defp evict_oldest_tabs(state, excess) do
    current = current_id(state)

    victims =
      state.tab_order
      |> Enum.reject(&(&1 == current))
      |> Enum.take(excess)

    state = Enum.reduce(victims, state, &close_evicted_tab/2)
    refresh_targets(state)
  end

  # Best-effort: eviction is housekeeping for the just-served `open`, so a failed
  # close is logged (never swallowed) and the open still succeeds — the next
  # open re-attempts the trim.
  defp close_evicted_tab(tab_id, state) do
    case Map.fetch(state.targets, tab_id) do
      {:ok, tab} -> close_target(tab, state)
      :error -> state
    end
  end

  defp close_target(tab, state) do
    case command(state, "Target.closeTarget", %{targetId: tab.target_id}) do
      {:ok, _result} ->
        Logger.debug("browser: closed tab #{tab.id} to stay within max_tabs")
        state

      {:error, error} ->
        Logger.warning("browser: tab-cap eviction failed for #{tab.id}: #{inspect(error)}")
        state
    end
  end

  # A conversation with no tab of its own opens one, as `open` would, rather
  # than navigating a tab another conversation is working in.
  defp navigate_chain(uri, args, mark, state) do
    case Map.get(args, "target") do
      nil -> navigate_current(uri, mark, state)
      target -> navigate_named(target, uri, mark, state)
    end
  end

  defp navigate_named(target, uri, mark, state) do
    with {:ok, tab, state} <- resolve_tab(target, state) do
      navigate_tab(tab, uri, mark, state)
    end
  end

  defp navigate_current(uri, mark, state) do
    case current_tab(state) do
      {:ok, tab, state} -> navigate_tab(tab, uri, mark, state)
      :none -> create_tab(uri, leaving_mark(mark, uri), state)
    end
  end

  defp leaving_mark(:none, _uri), do: :none
  defp leaving_mark(mark, uri), do: %{mark | leaving: leaving_document(uri)}

  defp navigate_tab(tab, uri, mark, state) do
    requested = URI.to_string(uri)

    with {:ok, tab, state} <- attach(tab, state),
         {:ok, _} <- command(state, "Page.enable", %{}, tab.session_id),
         {:ok, navigated} <-
           command(
             state,
             "Page.navigate",
             %{url: requested},
             tab.session_id,
             state.config.navigation_timeout_ms
           ),
         :ok <- loaded(navigated, state),
         {:ok, final_url} <- committed_url(tab, requested, state),
         {:ok, _committed, state} <- navigation_verdict(final_url, state),
         {:ok, state} <- refresh_targets(state),
         {:ok, live, state} <- resolve_tab(tab.id, state) do
      # The refreshed entry carries the tab's new title, and the session this
      # navigation attached goes back on it: `refresh_targets/1` rebuilds the tab
      # set from the browser and keeps no sessions, and a session dropped here is
      # leaked and re-opened by the next call — `open` navigates every tab it
      # makes through here.
      live = %{live | session_id: tab.session_id}
      settled = %{live | url: final_url}
      observe_navigation(tab_result(settled), settled, put_in(state.targets[live.id], live), mark)
    end
  end

  # A request that reached no document — a name that does not resolve, a
  # refused connection, a server that is down — is answered with the network
  # error, and Chrome commits its own error page, whose `chrome-error:` address
  # the committed-URL check would refuse as a scheme: a site that is merely
  # down would read as a policy refusal. The answer is the load's instead, over
  # the state holding the session and watch this call opened, since the tab
  # lives on. A download and a 204 answer `net::ERR_ABORTED` and commit
  # nothing, so they go on to the committed-URL read as any other navigation.
  defp loaded(%{"errorText" => error}, state)
       when is_binary(error) and error not in ["", "net::ERR_ABORTED"] do
    {:error,
     Error.new("navigation_failed", "Could not load the page: #{error}", %{"net_error" => error}),
     state}
  end

  defp loaded(_navigated, _state), do: :ok

  # The post-navigation final-URL check (redirect SSRF guard) must read the
  # COMMITTED document URL, not Target.getTargets — Page.navigate returns once
  # navigation is initiated, so getTargets still shows the stale/empty
  # pre-commit URL and validating "" wrongly fails as "missing scheme". Reading
  # location.href reflects the committed URL once the navigation commits; if it
  # is not yet available, fall back to the already-validated requested URL.
  defp committed_url(tab, requested, state) do
    case evaluate(tab, "location.href", state) do
      {:ok, result} ->
        case runtime_value(result) do
          url when is_binary(url) and url not in ["", "about:blank"] -> {:ok, url}
          _other -> {:ok, requested}
        end

      {:error, %Error{} = error} ->
        {:error, error}
    end
  end

  defp snapshot_chain(opts, args, state) do
    read_page(args, state, &snapshot_tab(opts, &1, &2))
  end

  # THE read gate — the single preamble every verb that returns bytes read from
  # a page goes through. `navigate` refuses a private final URL, but the read
  # verbs consulted no policy at all, so a page that redirected or scripted
  # itself onto a private host handed the model everything it found there. The
  # first version of this gate lived inside `snapshot` alone, which left `act
  # get`, `screenshot`, `pdf`, `cookies` and `storage` returning the very
  # document snapshot had just refused: the gate was bypassed by choosing a
  # different verb, at zero cost. Gating in the shared preamble makes a bypass
  # require deleting this call, not picking another verb —
  # `profile_server_guards_test.exs` walks the whole advertised action surface
  # to keep it that way.
  #
  # The gate runs BEFORE the read, not after: `screenshot` and `pdf` persist
  # their bytes as a workspace artifact, so a post-read refusal would still
  # leave the private page sitting on disk for any file tool to open.
  defp read_page(args, state, read_fun) when is_map(args) and is_function(read_fun, 2) do
    with {:ok, tab, state} <- resolve_tab(Map.get(args, "target"), state),
         {:ok, tab, state} <- attach(tab, state),
         {:ok, tab, state} <- live_page(tab, state) do
      keep_state(read_fun.(tab, state), state)
    end
  end

  # The gate may have taken document responses out of the mailbox
  # (`absorb_documents/1`), so the state holding them must outlive a read that
  # fails after it: dropped, the next read would find those documents never
  # served at all.
  defp keep_state({:error, %Error{} = error}, state), do: {:error, error, state}
  defp keep_state(reply, _state), do: reply

  # The read gate asks ONE question — may this document be returned — and
  # `document_verdict/3` is where that question lives.
  defp live_page(tab, state) do
    with {:ok, tab} <- live_meta(tab, state),
         {:ok, state} <- document_verdict(tab, tab.url, state) do
      {:ok, tab, state}
    end
  end

  # The document question, on the live address the read already holds. First
  # `Policy.read_verdict/2`: an explicit scheme allow-list (http/https,
  # `about:blank`, and a `blob:` whose inner origin is allowed) and then the host
  # rules on the host it holds. Reusing `Policy.validate_url/2` whole is a
  # NAVIGATION policy and would refuse a page that legitimately committed to a
  # `blob:` URL, naming a navigation the model never made. Then where the
  # document's name actually points, which no spelling of it decides.
  defp document_verdict(tab, url, state) do
    with :ok <- Policy.read_verdict(url, state.config),
         {:ok, state} <- absorb_documents(state) do
      {answers, state} = document_answers(tab, url, state)
      read_answers_verdict(url, answers, state)
    else
      {:error, %Error{} = error} -> {:error, error, state}
      {:error, %Error{}, _state} = unsettled -> unsettled
    end
  end

  # Every answer there is to where the document's name points: the address
  # Chrome reports it served the document from, when the watch saw it arrive,
  # and the name's lookup, the cached one navigations ask too (`lookup/2`). The
  # lookup is all a document nobody watched arrive has: a tab the page opened
  # itself loads before anything can attach to it, and a handed-over tab's page
  # loaded before the grant.
  defp document_answers(tab, url, state) do
    served = List.wrap(get_in(state.served_from, [tab.id, :documents, document_key(url)]))
    {looked_up, state} = name_answers(URI.parse(url), state)
    {served ++ looked_up, state}
  end

  defp name_answers(uri, state) do
    case Policy.resolution_host(uri, state.config) do
      {:ok, host} -> lookup(host, state)
      :none -> {[], state}
    end
  end

  defp read_answers_verdict(url, answers, state) do
    case Policy.read_answers_verdict(url, answers, state.config) do
      :ok -> {:ok, state}
      {:error, %Error{} = error} -> {:error, error, state}
    end
  end

  # Where the page is, what it is called and how far its document has loaded,
  # which every read reports, and how many elements and how much body text it
  # has, which a settle compares from poll to poll (`settle/5`), as the app's
  # pane does. One expression, so a poll stays one round trip.
  @live_meta_js "({url: document.location.href, title: document.title, " <>
                  "ready: document.readyState, " <>
                  "elements: document.getElementsByTagName('*').length, " <>
                  "text: document.body ? document.body.textContent.length : 0})"

  # The url/title a read reports must be LIVE — the cached Target.getTargets
  # values lag a client-side or redirect navigation, which is why fresh content
  # could appear under a stale url/title.
  #
  # When the live url cannot be read the answer is a REFUSAL, never the cached
  # url. "Execution context was destroyed" is routine in the moments right after
  # a commit (an action-timeout expiry produces the same `{:error, _}`), so
  # falling back would hand the gate the exact value the commit invalidated and
  # the gate would pass the page it exists to refuse. A hostile page can force
  # the shape-mismatch branch on purpose: `document.title` is a configurable
  # accessor on `Document.prototype`, so `Object.defineProperty(document,
  # 'title', {get(){throw 0}})` makes the whole expression throw and the result
  # carries no "url" key. `document.location` itself is unforgeable, which is
  # why the gate reads it and not a page-supplied value.
  defp live_meta(tab, state) do
    case evaluate(tab, @live_meta_js, state) do
      {:ok, result} -> live_tab(tab, runtime_value(result))
      {:error, %Error{} = error} -> {:error, live_url_unavailable(error.message)}
    end
  end

  defp live_tab(tab, %{"url" => url} = meta) when is_binary(url) do
    tab = %{tab | url: url, title: Map.get(meta, "title") || tab.title}
    {:ok, Map.put(tab, :ready_state, Map.get(meta, "ready"))}
  end

  defp live_tab(_tab, other), do: {:error, live_url_unavailable(bounded_inspect(other))}

  # Kept distinct from `read_blocked`: the page's address could not be READ, so
  # the policy could not be applied at all. Different cause, different fix — the
  # model retries the action instead of concluding the host is forbidden.
  defp live_url_unavailable(detail) do
    Error.new(
      "read_url_unavailable",
      "Could not read the page's live URL, so the browser read policy could not be " <>
        "applied and the read was refused. Usually a page that navigated a moment " <>
        "ago; take the action again.",
      %{"reason" => detail}
    )
  end

  defp bounded_inspect(value), do: inspect(value, limit: 5, printable_limit: 120)

  # The Accessibility domain is CYCLED (disable → enable) so getFullAXTree is
  # built from the CURRENT document: Chrome otherwise serves the domain's cached
  # tree, which lags a navigation or SPA swap. Observed live (2026-07-26): a
  # snapshot 4s after lichess navigated to the created game returned the
  # HOMEPAGE tree under the live game url — the model went element-blind at the
  # exact moment its game began. Same family as `live_meta/2` above, which
  # already distrusts the cached url/title.
  defp snapshot_tab(opts, tab, state) do
    with {:ok, tab, state} <- loaded_page(tab, state),
         {:ok, rendered} <- render_tab(opts, tab, state, :none) do
      {:ok, snapshot_result(tab, rendered), remember_snapshot(state, tab, opts, rendered)}
    end
  end

  # A `snapshot` that finds a load in flight waits for the page through the
  # settle a look after an act uses, within the same budget, and then reads it
  # as it stands: at the budget `ready_state` says it was still loading. The read
  # gate is asked again of the page the wait ended on, which need not be the one
  # it was first asked about. A finished page is read at once.
  defp loaded_page(%{ready_state: "complete"} = tab, state), do: {:ok, tab, state}

  defp loaded_page(tab, state) do
    deadline = state.now_fn.() + Config.act_limits().settle_budget_ms

    case settle(tab, state, %{leaving: nil}, deadline, nil) do
      {verdict, _settled} when verdict in [:ok, :partial] -> live_page(tab, state)
      {:blocked, %Error{} = error} -> {:error, error, state}
      {:error, reason} -> {:error, live_url_unavailable(bounded_inspect(reason)), state}
    end
  end

  defp render_tab(opts, tab, state, deadline) do
    with {:ok, _} <-
           command(state, "Accessibility.disable", %{}, tab.session_id, budget(deadline, state)),
         {:ok, _} <-
           command(state, "Accessibility.enable", %{}, tab.session_id, budget(deadline, state)),
         {:ok, %{"nodes" => nodes}} when is_list(nodes) <-
           command(
             state,
             "Accessibility.getFullAXTree",
             %{},
             tab.session_id,
             budget(deadline, state)
           ) do
      Snapshot.render(nodes, opts)
    else
      {:error, %Error{} = error} -> {:error, error}
      reply -> {:error, ax_tree_unreadable(reply)}
    end
  end

  # A reply that succeeded and carried no tree — no `nodes` key, or the key
  # present and null, which matches the shape above and would otherwise die one
  # call later inside `Snapshot.render/2`'s own guard. Typed here, at the one
  # place that reads it, so a `snapshot` says what happened instead of raising —
  # and so the post-action observation, which runs with a click already made,
  # can report `unobserved` rather than take the profile down.
  defp ax_tree_unreadable(reply) do
    Error.new(
      "snapshot_unavailable",
      "The browser answered the accessibility request with no tree, so the page could not be " <>
        "read. Take the snapshot again.",
      %{"reason" => bounded_inspect(reply)}
    )
  end

  # `:none` hands `command/5` the configured action timeout; a deadline hands it
  # what is LEFT of the observation budget, so three AX commands can never cost
  # three budgets.
  defp budget(:none, _state), do: nil
  defp budget(deadline, state), do: max(deadline - state.now_fn.(), 1)

  # The ref map and the mark a later observation compares against are written
  # together, because they describe the same view of the same page.
  defp remember_snapshot(state, tab, opts, rendered) do
    refs = Map.new(rendered.refs, &{&1.ref, &1})
    # A mark taken from a page that is already loaded has no document to leave.
    mark = %{opts: opts, hash: :crypto.hash(:sha256, rendered.text), leaving: nil}

    state
    |> put_in([:ref_maps, tab.id], refs)
    |> put_in([:observations, tab.id], mark)
  end

  # A blocked page runs no script and settles no promise, so these three would
  # sit out their whole budget for nothing.
  defp run_advanced(action, _args, %{dialogs: [_dialog | _rest]})
       when action in ["act", "upload", "webmcp"] do
    {:error,
     Error.new(
       "dialog_blocked",
       "A JavaScript dialog is blocking browser actions. Clear it first with the " <>
         "`dialog` action (`decision`: \"accept\" or \"dismiss\"), then retry this action."
     )}
  end

  defp run_advanced("focus", args, state) do
    with {:ok, tab, state} <- resolve_tab(Map.get(args, "target"), state),
         {:ok, _} <- command(state, "Target.activateTarget", %{targetId: tab.target_id}) do
      {:ok, tab_result(tab), put_current(state, tab.id)}
    end
  end

  defp run_advanced("close", args, state) do
    with {:ok, tab, state} <- resolve_tab(Map.get(args, "target"), state),
         {:ok, _} <- command(state, "Target.closeTarget", %{targetId: tab.target_id}),
         {:ok, state} <- refresh_targets(state) do
      {:ok, %{"ok" => true, "closed" => tab.id}, state}
    end
  end

  defp run_advanced("screenshot", args, state), do: capture_screenshot(args, state)
  defp run_advanced("pdf", args, state), do: print_pdf(args, state)

  # Console entries are page text — a page chooses what it logs, and a page that
  # redirected or was clicked onto a blocked host logs there too. It reads like a
  # browser-scoped buffer, which is exactly why it was the one read verb serving
  # bytes the gate had already refused for the same tab.
  defp run_advanced("console", args, state), do: read_page(args, state, &console_entries/2)
  defp run_advanced("dialog", args, state), do: handle_dialog(args, state)
  defp run_advanced("cookies", args, state), do: handle_cookies(args, state)
  defp run_advanced("storage", args, state), do: handle_storage(args, state)
  defp run_advanced("upload", args, state), do: upload_file(args, state)
  defp run_advanced("download", args, state), do: wait_download(args, state)
  defp run_advanced("act", args, state), do: handle_act(args, state)

  defp run_advanced("webmcp", args, state),
    do: read_page(args, state, &webmcp_page(args, &1, &2))

  defp console_entries(_tab, state),
    do: {:ok, %{"ok" => true, "entries" => Enum.reverse(state.console)}, state}

  defp capture_screenshot(args, state), do: read_page(args, state, &screenshot_page(args, &1, &2))

  defp screenshot_page(args, tab, state) do
    format = screenshot_format(Map.get(args, "format", "png"))
    params = screenshot_params(args, format)
    extension = if format == "jpeg", do: "jpg", else: "png"

    with {:ok, params} <- full_page_params(args, params, tab, state),
         {:ok, %{"data" => data}} <-
           command(state, "Page.captureScreenshot", params, tab.session_id),
         {:ok, bytes} <- decode_artifact(data),
         :ok <- within_size(bytes, state.config),
         {:ok, path} <- write_artifact(state, "screenshots", extension, bytes),
         {:ok, dpr_result} <- evaluate(tab, "window.devicePixelRatio", state) do
      {:ok, screenshot_result(tab, path, format, runtime_value(dpr_result)), state}
    end
  end

  defp screenshot_result(tab, path, format, device_pixel_ratio) do
    %{
      "ok" => true,
      "target" => tab.id,
      "path" => path,
      "mime_type" => "image/#{format}",
      # The capture is DEVICE pixels (fromSurface); page coordinates
      # (`click_coords`, `get field=rect`) are CSS pixels. This ratio converts:
      # on a 2x display a point read off this image must be halved.
      "device_pixel_ratio" => device_pixel_ratio
    }
  end

  defp print_pdf(args, state), do: read_page(args, state, &pdf_page/2)

  defp pdf_page(tab, state) do
    with {:ok, %{"data" => data}} <- command(state, "Page.printToPDF", %{}, tab.session_id),
         {:ok, bytes} <- decode_artifact(data),
         {:ok, path} <- write_artifact(state, "pdf", "pdf", bytes) do
      {:ok, %{"ok" => true, "target" => tab.id, "path" => path, "mime_type" => "application/pdf"},
       state}
    end
  end

  defp within_size(bytes, %Config{} = config) do
    if byte_size(bytes) <= config.screenshot_max_bytes do
      :ok
    else
      {:error,
       Error.new(
         "screenshot_too_large",
         "Screenshot exceeded #{config.screenshot_max_bytes} bytes; use a viewport capture or jpeg format",
         %{"bytes" => byte_size(bytes)}
       )}
    end
  end

  defp screenshot_format("jpeg"), do: "jpeg"
  defp screenshot_format("png"), do: "png"
  defp screenshot_format(_format), do: "png"

  defp screenshot_params(args, format) do
    params = %{
      format: format,
      fromSurface: true,
      captureBeyondViewport: Map.get(args, "full_page", false)
    }

    if format == "jpeg" and is_integer(args["quality"]) do
      Map.put(params, :quality, min(max(args["quality"], 1), 100))
    else
      params
    end
  end

  defp full_page_params(%{"full_page" => true}, params, tab, state) do
    with {:ok, %{"contentSize" => size}} <-
           command(state, "Page.getLayoutMetrics", %{}, tab.session_id) do
      max_side = state.config.screenshot_max_side_px

      clip = %{
        x: 0,
        y: 0,
        width: min(size["width"], max_side),
        height: min(size["height"], max_side),
        scale: 1
      }

      {:ok, Map.put(params, :clip, clip)}
    end
  end

  defp full_page_params(_args, params, _tab, _state), do: {:ok, params}

  defp decode_artifact(data) when is_binary(data) do
    case Base.decode64(data) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:error, Error.new("artifact_decode_failed", "Browser artifact data was invalid")}
    end
  end

  defp handle_dialog(%{"decision" => decision} = args, state)
       when decision in ["accept", "dismiss"] do
    accept? = decision == "accept"
    params = %{accept: accept?, promptText: Map.get(args, "text", "")}

    with {:ok, tab, state} <- resolve_tab(Map.get(args, "target"), state),
         {:ok, tab, state} <- attach(tab, state),
         {:ok, _} <- command(state, "Page.handleJavaScriptDialog", params, tab.session_id) do
      {:ok, %{"ok" => true, "dialog" => decision}, %{state | dialogs: []}}
    end
  end

  defp handle_dialog(_args, state) do
    {:ok, %{"ok" => true, "dialogs" => Enum.reverse(state.dialogs)}, state}
  end

  defp handle_cookies(%{"kind" => "clear"}, state) do
    with {:ok, _} <- command(state, "Network.clearBrowserCookies", %{}) do
      {:ok, %{"ok" => true, "cleared" => true}, state}
    end
  end

  defp handle_cookies(args, state), do: read_page(args, state, &cookie_list/2)

  # Browser-scoped rather than tab-scoped, but it is still a read served while
  # the model sits on a page, so it joins the invariant with every other read
  # verb instead of being argued about one verb at a time. `clear` above is a
  # write and stays reachable — the model must be able to clean up from a page
  # this gate refuses to read.
  defp cookie_list(_tab, state) do
    with {:ok, %{"cookies" => cookies}} <- command(state, "Network.getAllCookies", %{}) do
      {:ok, %{"ok" => true, "cookies" => Enum.map(cookies, &redact_cookie/1)}, state}
    end
  end

  # Never surface cookie values to the model or traces — they include session
  # and auth tokens. Return only non-secret metadata.
  defp redact_cookie(cookie) when is_map(cookie) do
    Map.take(cookie, [
      "name",
      "domain",
      "path",
      "secure",
      "httpOnly",
      "sameSite",
      "expires",
      "session",
      "size"
    ])
  end

  defp handle_storage(args, state), do: read_page(args, state, &storage_page(args, &1, &2))

  defp storage_page(args, tab, state) do
    store = Map.get(args, "kind", "local")
    expression = storage_expression(store, Map.get(args, "key"), Map.get(args, "value"))

    with {:ok, result} <- evaluate(tab, expression, state) do
      {:ok, %{"ok" => true, "result" => runtime_value(result)}, state}
    end
  end

  defp upload_file(args, state) do
    with {:ok, path} <- Upload.confined_path(args["path"]),
         {:ok, tab, state} <- resolve_tab(Map.get(args, "target"), state),
         {:ok, tab, state} <- attach(tab, state),
         {:ok, ref_data} <- ref_data(tab, args["ref"], state),
         params <- %{backendNodeId: ref_data.backend_node_id, files: [path]},
         {:ok, _} <- command(state, "DOM.setFileInputFiles", params, tab.session_id) do
      {:ok, %{"ok" => true, "target" => tab.id, "uploaded" => Path.basename(path)}, state}
    end
  end

  defp wait_download(args, state) do
    config = state.config

    timeout =
      bounded(Map.get(args, "timeout_ms"), config.download_default_ms, config.download_max_ms)

    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_download(state, deadline)
  end

  defp handle_act(%{"kind" => "click_coords"} = args, state) do
    with {:ok, tab, state} <- resolve_tab(Map.get(args, "target"), state),
         {:ok, tab, state} <- attach(tab, state),
         :ok <- mouse_click(state, tab.session_id, args["x"], args["y"]),
         {:ok, state} <- refresh_targets(state) do
      coords_result(tab, state)
    end
  end

  defp handle_act(%{"kind" => kind, "ref" => ref} = args, state)
       when kind in ["click", "fill", "type", "hover", "submit"] do
    with {:ok, tab, state} <- resolve_tab(Map.get(args, "target"), state),
         {:ok, tab, state} <- attach(tab, state),
         {:ok, box} <- ref_box(tab, ref, state) do
      ref_action(kind, args, tab, box, state)
    end
  end

  # Every ref is checked against the tab's CURRENT ref map before the first
  # keystroke: a form half filled from a stale snapshot is worse than one not
  # filled at all, because the model cannot tell which fields took. The fields
  # then go through the same clear-then-insert path a single `fill` uses, in
  # order, and the first failure stops the call. No click, no submit, no
  # navigation — and no observation, because a fill rarely restructures a page.
  defp handle_act(%{"kind" => "fill_form", "fields" => fields} = args, state)
       when is_list(fields) do
    with :ok <- fillable_fields(fields),
         {:ok, tab, state} <- resolve_tab(Map.get(args, "target"), state),
         {:ok, tab, state} <- attach(tab, state),
         :ok <- known_refs(fields, tab, state),
         {:ok, filled} <- fill_fields(fields, tab, state),
         {:ok, state} <- refresh_targets(state) do
      result = %{
        "ok" => true,
        "target" => tab.id,
        "action" => "fill_form",
        "filled" => filled,
        "tabs" => tab_values(state)
      }

      {:ok, result, state}
    end
  end

  # The floor under a direct call. `FermixCore.Browser.validate_act_args/2` is
  # what teaches the model the shape; this is here so a call that arrives
  # without it is told which argument is missing, not that the kind is unknown.
  defp handle_act(%{"kind" => "fill_form"}, _state),
    do: {:error, Error.new("missing_arg", @fill_form_shape)}

  defp handle_act(%{"kind" => "press", "key" => key} = args, state) when is_binary(key) do
    with {:ok, tab, state} <- resolve_tab(Map.get(args, "target"), state),
         {:ok, tab, state} <- attach(tab, state),
         {:ok, _} <- key_event(state, tab.session_id, key),
         {:ok, state} <- refresh_targets(state) do
      result = %{
        "ok" => true,
        "target" => tab.id,
        "action" => "press",
        "tabs" => tab_values(state)
      }

      # Only Enter. An arrow key or Tab moves focus, which changes the
      # accessibility tree, so observing every press would hand back a full
      # snapshot per keystroke.
      {result, state} =
        observe_page(result, tab, state, :none, observe_deadline(key == "Enter", tab, state))

      {:ok, result, state}
    end
  end

  defp handle_act(%{"kind" => "get"} = args, state), do: handle_get(args, state)
  defp handle_act(%{"kind" => "wait"} = args, state), do: wait_for(args, state)

  defp handle_act(args, _state),
    do: {:error, Error.new("invalid_action", "Unsupported act kind: #{inspect(args["kind"])}")}

  defp coords_result(tab, state) do
    deadline = observe_deadline(true, tab, state)

    result =
      %{
        "ok" => true,
        "target" => tab.id,
        "action" => "click_coords",
        "tabs" => tab_values(state)
      }
      # The same receipt ref clicks carry: the model confirms a navigation (or
      # its absence) from the result instead of taking another look. Read
      # through `receipt/3` because the mouse event has already been dispatched
      # — a read that fails must not report the click as failed.
      |> Map.merge(url_receipt(state, tab, deadline))

    {result, state} = observe_page(result, tab, state, :none, deadline)
    {:ok, result, state}
  end

  # The observation budget starts HERE, before the action's own receipt read,
  # because that read is page script too: on a page the click has just blocked
  # with a JS dialog it alone would sit out the full action timeout, and the
  # whole look after an action is meant to cost about a second and a half.
  # `observe_deadline/3` answers `:none` for an action or a tab that will not be
  # observed, and those calls keep exactly the timeouts they had.
  defp ref_action(kind, args, tab, box, state) do
    deadline = observe_deadline(kind in @observing_kinds, tab, state)

    with {:ok, result} <- run_ref_action(kind, args, tab, box, state, deadline),
         {:ok, state} <- refresh_targets(state) do
      result = Map.put(result, "tabs", tab_values(state))
      {result, state} = observe_page(result, tab, state, :none, deadline)
      {:ok, result, state}
    end
  end

  defp run_ref_action("click", _args, tab, box, state, deadline) do
    with :ok <- mouse_click(state, tab.session_id, box.x, box.y) do
      result = %{"ok" => true, "target" => tab.id, "action" => "click"}
      {:ok, Map.merge(result, url_receipt(state, tab, deadline))}
    end
  end

  defp run_ref_action("hover", _args, tab, box, state, _deadline) do
    with {:ok, _} <- mouse_event(state, tab.session_id, "mouseMoved", box.x, box.y) do
      {:ok, %{"ok" => true, "target" => tab.id, "action" => "hover"}}
    end
  end

  # `fill` REPLACES the field: click it, clear the value on the resolved node
  # (set `.value=""` / `.textContent=""` and fire input+change so framework-
  # controlled inputs update), then insert the text. This is the fix for the
  # `Rome` -> `RomeAmsterdam` append bug — the old keystroke select-all used
  # `modifiers: 6` (Ctrl+Shift, not Ctrl) and never cleared.
  defp run_ref_action("fill", args, tab, box, state, _deadline) do
    with :ok <- mouse_click(state, tab.session_id, box.x, box.y),
         {:ok, ref_data} <- ref_data(tab, args["ref"], state),
         :ok <- clear_field(state, tab.session_id, ref_data.backend_node_id),
         {:ok, _} <- command(state, "Input.insertText", %{text: args["text"]}, tab.session_id) do
      result = %{"ok" => true, "target" => tab.id, "action" => "fill"}
      {:ok, Map.merge(result, value_receipt(state, tab, ref_data))}
    end
  end

  # `type` APPENDS at the cursor (use only to add to existing content, e.g. to
  # trigger typeahead/autocomplete on a field that already holds a value).
  defp run_ref_action("type", args, tab, box, state, _deadline) do
    with :ok <- mouse_click(state, tab.session_id, box.x, box.y),
         {:ok, ref_data} <- ref_data(tab, args["ref"], state),
         {:ok, _} <- command(state, "Input.insertText", %{text: args["text"]}, tab.session_id) do
      result = %{"ok" => true, "target" => tab.id, "action" => "type"}
      {:ok, Map.merge(result, value_receipt(state, tab, ref_data))}
    end
  end

  # `submit` completes a form: find the form owning the ref and click its primary
  # control (Search / Go / Submit), so a filled-but-unsubmitted form can't be
  # mistaken for a finished task. Returns the clicked label + the resulting url.
  defp run_ref_action("submit", args, tab, _box, state, deadline) do
    with {:ok, ref_data} <- ref_data(tab, args["ref"], state),
         {:ok, label} <-
           click_primary_submit(state, tab.session_id, ref_data.backend_node_id, args["ref"]) do
      result = %{"ok" => true, "target" => tab.id, "action" => "submit", "submitted" => label}
      {:ok, Map.merge(result, url_receipt(state, tab, deadline))}
    end
  end

  # The floor under a direct call, in the facade's words and for the same three
  # reasons it has them — plus one only this side knows: a non-map entry raises
  # inside the ref check below, and a nil `text` would be typed into the page.
  # `webmcp_plan/2` keeps the same kind of floor under `op`.
  defp fillable_fields([]), do: {:error, Error.new("missing_arg", @fill_form_shape)}

  defp fillable_fields(fields) do
    max = Config.act_limits().form_fields

    if length(fields) > max do
      {:error,
       Error.new(
         "invalid_arg",
         "fill_form takes at most #{max} fields, and this call sent #{length(fields)}. " <>
           "Fill the rest in a second call."
       )}
    else
      first_unfillable(fields)
    end
  end

  defp first_unfillable(fields) do
    case Enum.find_index(fields, &(not fillable?(&1))) do
      nil -> :ok
      index -> {:error, unfillable_field_error(index + 1)}
    end
  end

  defp fillable?(%{"ref" => ref, "text" => text})
       when is_binary(ref) and ref != "" and is_binary(text),
       do: true

  defp fillable?(_field), do: false

  defp unfillable_field_error(position) do
    Error.new(
      "invalid_arg",
      "fill_form field #{position} must be an object with `ref` (an element ref from the " <>
        "latest snapshot) and `text` (the string to put in it, possibly empty)."
    )
  end

  defp known_refs(fields, tab, state) do
    fields
    |> Enum.map(&Map.get(&1, "ref"))
    |> Enum.reject(&known_ref?(&1, tab, state))
    |> case do
      [] -> :ok
      unknown -> {:error, unknown_refs_error(unknown)}
    end
  end

  defp known_ref?(ref, tab, state), do: match?({:ok, _}, ref_data(tab, ref, state))

  # Same verdict and same recovery as `stale_ref` on a single ref, plus the one
  # fact that only this call can report: nothing was typed.
  defp unknown_refs_error(refs) do
    Error.new(
      "stale_ref",
      "fill_form filled nothing. Stale or unknown refs: #{named_refs(refs)}. Refs belong to " <>
        "the snapshot they came from, and the page has changed since. Take a fresh `snapshot` " <>
        "and fill the form with refs from it."
    )
  end

  defp named_refs(refs),
    do: Enum.map_join(refs, ", ", &bounded_text(&1, Config.act_limits().ref_chars))

  defp fill_fields(fields, tab, state) do
    fields
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {field, index}, {:ok, filled} ->
      case fill_field(field, tab, state) do
        {:ok, receipt} -> {:cont, {:ok, [receipt | filled]}}
        {:error, %Error{} = error} -> {:halt, {:error, partial_fill(error, index, filled)}}
      end
    end)
    |> case do
      {:ok, filled} -> {:ok, Enum.reverse(filled)}
      {:error, %Error{} = error} -> {:error, error}
    end
  end

  defp fill_field(%{"ref" => ref} = field, tab, state) do
    args = %{"ref" => ref, "text" => Map.get(field, "text")}

    with {:ok, box} <- ref_box(tab, ref, state),
         {:ok, result} <- run_ref_action("fill", args, tab, box, state, :none) do
      {:ok, result |> Map.take(["value"]) |> Map.put("ref", ref)}
    end
  end

  # Refs and indexes only. A field's value and a page's validation message are
  # page-controlled text, and page text must never sit bare in one of our own
  # sentences — `webmcp_tool_threw` wraps it in the content delimiters for that
  # reason, and an error detail carries no such wrapper.
  defp partial_fill(%Error{} = error, index, filled) do
    details =
      Map.merge(error.details, %{
        "failed_index" => index,
        "filled" => filled |> Enum.reverse() |> Enum.map(&Map.fetch!(&1, "ref"))
      })

    %{error | details: details}
  end

  @clear_field_js """
  function() {
    if (this.isContentEditable) { this.textContent = ''; }
    else { this.value = ''; }
    this.dispatchEvent(new Event('input', { bubbles: true }));
    this.dispatchEvent(new Event('change', { bubbles: true }));
  }
  """

  defp clear_field(state, session_id, backend_node_id) do
    with {:ok, %{"object" => %{"objectId" => object_id}}} <-
           command(state, "DOM.resolveNode", %{backendNodeId: backend_node_id}, session_id),
         {:ok, _} <-
           command(
             state,
             "Runtime.callFunctionOn",
             %{objectId: object_id, functionDeclaration: @clear_field_js, returnByValue: true},
             session_id
           ) do
      :ok
    end
  end

  @read_value_js """
  function() {
    if (this.isContentEditable) { return this.textContent; }
    return this.value;
  }
  """

  # Best-effort post-action receipts so the agent verifies a result without a
  # blind re-snapshot. Reads target the EXACT node (not document.activeElement,
  # which a page can steal). A read failure is logged (never swallowed) and the
  # field is simply omitted from the receipt.
  defp value_receipt(state, tab, ref_data) do
    receipt(%{}, "value", node_value(state, tab.session_id, ref_data.backend_node_id))
  end

  defp url_receipt(state, tab, deadline) do
    receipt(%{}, "url", url_value(state, tab, budget(deadline, state)))
  end

  defp node_value(state, session_id, backend_node_id) do
    with {:ok, %{"object" => %{"objectId" => object_id}}} <-
           command(state, "DOM.resolveNode", %{backendNodeId: backend_node_id}, session_id),
         {:ok, result} <-
           command(
             state,
             "Runtime.callFunctionOn",
             %{objectId: object_id, functionDeclaration: @read_value_js, returnByValue: true},
             session_id
           ) do
      {:ok, runtime_value(result)}
    end
  end

  defp url_value(state, tab, timeout_ms) do
    case evaluate(tab, "location.href", state, timeout_ms) do
      {:ok, result} -> {:ok, runtime_value(result)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp receipt(map, _key, {:ok, nil}), do: map
  defp receipt(map, key, {:ok, value}), do: Map.put(map, key, value)

  defp receipt(map, key, {:error, reason}) do
    Logger.warning("browser act receipt read failed for #{key}: #{inspect(reason)}")
    map
  end

  # ── what the action changed ────────────────────────────────────────────────

  # The document a new tab answers from until its request commits. The empty
  # document is complete and holds still, so a settle that did not know what it
  # was leaving would hand back the blank page the open exists to replace —
  # and a navigation that commits nothing (a download, a 204) leaves the tab on
  # it. Nothing to leave when the blank page IS the request.
  defp leaving_document(uri) do
    if URI.to_string(uri) == @initial_document, do: nil, else: @initial_document
  end

  # What a look after a navigation compares against when the tab holds no mark
  # of its own. §3.1's "only a tab the model has already snapshotted" is `act`'s
  # rule: a page loaded on request is a page the model asked to see, and a fresh
  # tab would otherwise never qualify. `hash: nil` equals no rendering, which is
  # why a fresh tab always reads as `changed`.
  #
  # Resolved HERE, before the navigation, exactly as the `snapshot` clause
  # resolves its options: a refused argument costs nothing, and the options are
  # the ones a bare `snapshot` call resolves rather than a second set of
  # literals.
  defp fresh_mark(%{"observe" => false}, _leaving, _state), do: {:ok, :none}

  # The floor under a direct call, as `fill_form` has one:
  # `FermixCore.Browser.validate_args/2` is what teaches the model the shape, and
  # a value that is not a boolean is refused rather than read as "observe after
  # all".
  defp fresh_mark(%{"observe" => observe}, _leaving, _state) when not is_boolean(observe),
    do: {:error, Error.new("invalid_arg", @observe_shape)}

  defp fresh_mark(_args, leaving, state) do
    with {:ok, opts} <- Config.snapshot_options(%{}, state.config) do
      {:ok, %{opts: opts, hash: nil, leaving: leaving}}
    end
  end

  # The look for the two verbs whose whole job is to put a page in front of the
  # model. The budget opens HERE: everything above it is the navigation itself,
  # which carries its own timeouts, and this budget bounds only the look. It is
  # the longer of the two because here the settle is the ONLY load wait —
  # `Target.createTarget` answers on creation and `Page.navigate` on commit.
  defp observe_navigation(result, _tab, state, :none), do: {:ok, result, state}

  defp observe_navigation(result, tab, state, mark) do
    deadline = state.now_fn.() + Config.act_limits().navigation_budget_ms
    {result, state} = observe_page(result, tab, state, mark, deadline)
    {:ok, result, state}
  end

  # When the budget opens, or `:none` for work that will not be observed at all:
  # the action does not restructure pages (a fill, a hover, an arrow key), or
  # this tab never asked to see one. A canvas driven purely by `click_coords`
  # is the second case, and an unrequested snapshot is the cost this exists to
  # remove.
  defp observe_deadline(false, _tab, _state), do: :none

  defp observe_deadline(true, tab, state) do
    if Map.has_key?(state.observations, tab.id),
      do: state.now_fn.() + Config.act_limits().settle_budget_ms,
      else: :none
  end

  defp observe_page(result, _tab, state, _fresh, :none), do: {result, state}

  # `fresh` is what a caller brings for a tab that holds no mark: `act` brings
  # `:none` (it looks only at a tab the model has already snapshotted, and an
  # action that closed its tab has had the mark pruned by `refresh_targets/1`),
  # a navigation brings one of its own.
  defp observe_page(result, tab, state, fresh, deadline) do
    case Map.get(state.observations, tab.id, fresh) do
      :none -> {result, state}
      mark -> observe_settled(result, mark, tab, state, deadline)
    end
  end

  # The attach is a no-op for every caller that acted on the tab first; a tab
  # `open` has just created has no session yet, and the look reads through one.
  # Its state is threaded on EVERY path below, or a session this call opened
  # would be dropped and the next one would attach a second time.
  defp observe_settled(result, mark, tab, state, deadline) do
    case attach(tab, state) do
      {:ok, tab, state} -> observe_attached(result, mark, tab, state, deadline)
      other -> {unobserved(result, other), state}
    end
  end

  # The action has already happened, so an observation failure must not fail it:
  # every branch below keeps the receipt and only says what could be seen. Same
  # rule as the receipts above — logged, never swallowed, never fatal.
  defp observe_attached(result, mark, tab, state, deadline) do
    case rendered_view(settle(tab, state, mark, deadline, nil), deadline, state) do
      {:ok, tab, deadline} ->
        observe_document(result, mark, tab, state, deadline)

      {:blocked, %Error{} = error} ->
        {page_refused(result, error), state}

      # Everything else is one fact: the page could not be seen. A CDP error, a
      # spent budget, or a reply the renderer cannot read all leave the action
      # itself standing, so the only honest report is `unobserved` and a log.
      other ->
        {unobserved(result, other), state}
    end
  end

  # The settle asked the host rules on every poll; the document about to be
  # rendered is asked the whole question once, where it was served from
  # included. The verdict's state is kept on every path below, because it may
  # have taken document responses out of the mailbox.
  defp observe_document(result, mark, tab, state, deadline) do
    case document_verdict(tab, tab.url, state) do
      {:ok, state} ->
        observe_render(result, mark, tab, state, deadline)

      {:error, %Error{code: "read_url_unavailable"} = error, state} ->
        {unobserved(result, error), state}

      {:error, %Error{} = error, state} ->
        {page_refused(result, error), state}
    end
  end

  defp observe_render(result, mark, tab, state, deadline) do
    case render_within(mark, tab, state, deadline) do
      {:ok, rendered} -> observed(result, mark, rendered, tab, state)
      other -> {unobserved(result, other), state}
    end
  end

  # One render, from one of two views of the page: the one that settled, or the
  # one the budget ran out on while the page was still building. The render
  # keeps what is left of the look's budget, which a navigation's settle that
  # ends early leaves most of, but never less than one settle budget: the
  # settle has just proved the page answers, its last poll may answer at the
  # deadline itself, and `render_within/4` will not start a render with a spent
  # deadline — a look bounded to nothing is how the caller was handed nothing at
  # all.
  defp rendered_view({verdict, tab}, deadline, state) when verdict in [:ok, :partial],
    do: {:ok, tab, max(deadline, state.now_fn.() + Config.act_limits().settle_budget_ms)}

  defp rendered_view(other, _deadline, _state), do: other

  # Poll until the page holds still, bounded by the budget: the document is
  # complete and its fingerprint (`fingerprint/1`) has read the same for
  # `rest_ms`. Every probe carries what is LEFT of the budget, and never less
  # than one poll (`live_meta_within/3`): a JS
  # dialog opened BY this action is not visible to this callback (dialog events
  # are only processed between callbacks) and blocks page script entirely, so
  # without the bound the observation would sit out the whole action budget.
  #
  # The real ceiling is not a flat budget and this does not pretend otherwise: a
  # command waits its own timeout and `command/5` adds `cdp_response_grace_ms`
  # on top, the last poll may begin at the deadline itself, and a page still
  # building at the deadline is then rendered inside one more settle budget — so
  # the worst case is the budget, plus one poll, plus one grace, plus that
  # render. That is the price of letting the server-side timer fire first with a
  # precise error, and of handing back a page that was nearly there rather than
  # nothing at all.
  defp settle(tab, state, mark, deadline, held) do
    case live_meta_within(tab, state, deadline) do
      {:ok, meta} -> settle_step(meta, tab, state, mark, deadline, held)
      {:error, reason} -> settle_retry(reason, tab, state, mark, deadline)
    end
  end

  # A CDP error is a not-yet-ready poll, not the answer: "Execution context was
  # destroyed" is routine in the moments after a commit, which is exactly when
  # this probe runs (see `live_meta/2`). Only the LAST error, with the budget
  # spent, is reported — and a page that answers nothing at all still ends here,
  # because every probe carries what is left of the budget. A poll that saw
  # nothing did not see the page holding still, so the rest starts again at the
  # next poll that answers.
  defp settle_retry(reason, tab, state, mark, deadline) do
    remaining = deadline - state.now_fn.()

    if remaining <= 0 do
      {:error, settle_reason(reason)}
    else
      state.sleep_fn.(min(state.config.wait_poll_interval_ms, remaining))
      settle(tab, state, mark, deadline, nil)
    end
  end

  defp settle_reason(%Error{code: code}), do: code
  defp settle_reason(reason), do: reason

  # The read gate, re-asked on EVERY poll rather than once: a page that scripts
  # itself onto a private host mid-settle must not have its text returned, and
  # this is the same rule `wait` follows for the same reason.
  defp settle_step(%{"url" => url} = meta, tab, state, mark, deadline, held)
       when is_binary(url) do
    case Policy.read_verdict(url, state.config) do
      :ok -> settle_ready(meta, url, tab, state, mark, deadline, hold(meta, held, state))
      {:error, %Error{} = error} -> {:blocked, error}
    end
  end

  defp settle_step(meta, _tab, _state, _mark, _deadline, _held),
    do: {:error, {:live_url_unavailable, bounded_inspect(meta)}}

  # What the page looked like at this poll, and since when it has looked so: a
  # fingerprint unlike the last poll's starts the rest again from now.
  defp hold(meta, held, state) do
    print = fingerprint(meta)

    case held do
      {^print, _since} -> held
      _new_or_changed -> {print, state.now_fn.()}
    end
  end

  # What a page is judged still by: where it is, what it is called, how many
  # elements it has and how much text, the four the app's pane compares too. A
  # click whose request is still re-rendering the page moves the last two while
  # the address holds. The ready state is not in it: "complete" is required on
  # its own (`settled?/4`).
  defp fingerprint(meta), do: Map.take(meta, ["url", "title", "elements", "text"])

  # The loop's bound. A document that never reaches "complete" — a hung
  # subresource, a streaming response — or a page that never stops changing
  # answers every probe in microseconds, so nothing but this check ends the
  # poll, and `request/2` is an `:infinity` call: an unbounded loop here is a
  # wedged profile, not a slow one. Checked BEFORE the sleep, and the sleep
  # never overruns the deadline, exactly as `continue_wait/4` does for `act
  # wait`.
  defp settle_ready(meta, url, tab, state, mark, deadline, {_print, since} = held) do
    now = state.now_fn.()

    cond do
      settled?(meta, url, mark, now - since) ->
        {:ok, settled_tab(tab, url, meta)}

      now >= deadline ->
        settle_expired(meta, url, tab, mark)

      true ->
        state.sleep_fn.(min(state.config.wait_poll_interval_ms, deadline - now))
        settle(tab, state, mark, deadline, held)
    end
  end

  # Settled: the document is complete, its fingerprint has read the same for
  # `rest_ms`, and it is not the one the caller said it was leaving.
  defp settled?(%{"ready" => "complete"}, url, %{leaving: leaving}, still_ms),
    do: url != leaving and still_ms >= Config.act_limits().rest_ms

  defp settled?(_meta, _url, _mark, _still_ms), do: false

  # The budget is spent and the page is still answering, still loading or still
  # changing. An ordinary site takes
  # seconds to reach "complete", so withholding the page here would spend the
  # whole wait AND still cost the snapshot turn this exists to remove: render
  # what is there, and let `ready_state` on the result say it was still
  # building. The exception is a tab that never left the document it was told to
  # leave — the requested page is not on it at all, so there is nothing honest
  # to hand back.
  defp settle_expired(_meta, url, _tab, %{leaving: url}), do: {:error, :settle_timeout}
  defp settle_expired(meta, url, tab, _mark), do: {:partial, settled_tab(tab, url, meta)}

  # The address the look ended on, and the state the document was in when it
  # did — the same field `snapshot_result/2` publishes, read the same way.
  defp settled_tab(tab, url, meta) do
    tab
    |> Map.put(:url, url)
    |> Map.put(:ready_state, Map.get(meta, "ready"))
  end

  # A poll's probe gets what is left of the budget, but never less than one poll
  # to answer in: the loop's last sleep may end on the deadline itself, and a
  # probe sent with no time left misses a reply the page was about to give, so
  # a page that answered all through the wait would end as one nobody could
  # read. That poll is the one the worst case above allows past the budget.
  defp live_meta_within(tab, state, deadline) do
    params = %{expression: @live_meta_js, returnByValue: true}
    timeout = max(deadline - state.now_fn.(), state.config.wait_poll_interval_ms)

    case command(state, "Runtime.evaluate", params, tab.session_id, timeout) do
      {:ok, result} -> {:ok, runtime_value(result)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp render_within(mark, tab, state, deadline) do
    if state.now_fn.() >= deadline do
      {:error, :settle_timeout}
    else
      render_tab(mark.opts, tab, state, deadline)
    end
  end

  # The ref map is replaced on BOTH verdicts, and only the text is withheld when
  # nothing changed. Identical text means identical ref names in identical
  # order, so the model's refs are unchanged from where it sits — but a page
  # that re-mounted identical-looking DOM (a routine framework re-render after a
  # click) has left the old backend node ids dead, and the next act would fail
  # on refs the model was just told to keep. The receipt's url is replaced too:
  # it was sampled before the navigation committed, and this one is the address
  # the page settled on.
  defp observed(result, mark, rendered, tab, state) do
    # `ready_state` rides every observed result, exactly as it rides a
    # `snapshot`: "loading" or "interactive" is how the model knows a thin page
    # is one that was still building when the budget ran out, rather than a page
    # with nothing on it.
    result =
      Map.merge(result, %{"url" => tab.url, "ready_state" => Map.get(tab, :ready_state)})

    state = remember_snapshot(state, tab, mark.opts, rendered)

    if :crypto.hash(:sha256, rendered.text) == mark.hash do
      {Map.put(result, "page", "unchanged"), state}
    else
      changed = %{
        "page" => "changed",
        "snapshot" => rendered.text,
        "truncated" => rendered.truncated
      }

      {Map.merge(result, changed), state}
    end
  end

  # The policy's own verdict is the `page` value: a blocked HOST and a document
  # that is not a web page at all are different failures with different fixes,
  # and one word for both sends the model looking for a host rule that was never
  # the problem.
  #
  # The blocked document's address and title go with its text. A page's title is
  # page text by this repo's own standard, and `live_row/2` has answered this
  # same verdict with the tab id and nothing else since the gate was written; an
  # action that lands on a refused page must not be the door around it. The id
  # stays, because a tab nobody can address is a tab nobody can close.
  defp page_refused(result, %Error{code: code} = error) do
    result
    |> Map.drop(["url", "title"])
    |> Map.merge(%{"page" => code, "page_reason" => error.message})
  end

  defp unobserved(result, reason) do
    Logger.warning(
      "browser act: the page could not be observed after the action: #{inspect(reason)}"
    )

    Map.put(result, "page", "unobserved")
  end

  # The form is the one the ref is in, and no other: a field in none (a
  # single-page login, a checkout of loose inputs) answers null, never the
  # page's first form, which is as often a header search or a newsletter box.
  @submit_js """
  function() {
    const form = this.form || this.closest('form');
    if (!form) { return null; }
    const sels = ['button[type="submit"]', 'input[type="submit"]', "[role='search'] button", 'button:not([type])', 'button'];
    for (const sel of sels) {
      const btn = form.querySelector(sel);
      if (btn) { btn.click(); return ((btn.innerText || btn.value || sel) + '').trim().slice(0, 80); }
    }
    if (form.requestSubmit) { form.requestSubmit(); } else { form.submit(); }
    return 'form.submit()';
  }
  """

  defp click_primary_submit(state, session_id, backend_node_id, ref) do
    with {:ok, %{"object" => %{"objectId" => object_id}}} <-
           command(state, "DOM.resolveNode", %{backendNodeId: backend_node_id}, session_id),
         {:ok, result} <-
           command(
             state,
             "Runtime.callFunctionOn",
             %{objectId: object_id, functionDeclaration: @submit_js, returnByValue: true},
             session_id
           ) do
      case runtime_value(result) do
        nil -> {:error, not_in_a_form(ref)}
        label -> {:ok, label}
      end
    end
  end

  # The script answers null only for a ref in no form: a form with no submit
  # control is sent by `requestSubmit`. Nothing was sent, so the page is as it
  # was and the refs the model holds still name it.
  defp not_in_a_form(ref) do
    Error.new(
      "no_form",
      "`#{ref}` is in no form, so nothing was submitted: click the page's own submit button."
    )
  end

  defp handle_get(args, state), do: read_page(args, state, &get_page(args, &1, &2))

  # The deterministic route onto a canvas-like surface: read the element's
  # viewport box, then click positions inside it with `click_coords` — the two
  # share the same CSS-viewport coordinate space, so no pixel guessing and no
  # dependency on where the window sits on the desktop.
  defp get_page(%{"field" => "rect", "selector" => selector}, tab, state)
       when is_binary(selector) do
    with {:ok, result} <- evaluate(tab, rect_expression(selector), state) do
      case runtime_value(result) do
        nil ->
          {:error, Error.new("not_found", "No element matches selector: #{selector}")}

        rect ->
          {:ok, %{"ok" => true, "target" => tab.id, "value" => rect}, state}
      end
    end
  end

  defp get_page(args, tab, state) do
    expression = get_expression(Map.get(args, "field", "text"))

    with {:ok, result} <- evaluate(tab, expression, state) do
      {:ok,
       %{"ok" => true, "target" => tab.id, "value" => capped_value(runtime_value(result), state)},
       state}
    end
  end

  # `text`/`html` on a heavy page can be megabytes; a get result rides straight
  # into model context, so it is capped like snapshots are (UTF-8 safe).
  defp capped_value(value, state) when is_binary(value) do
    max = state.config.snapshot_max_chars

    case String.split_at(value, max) do
      {head, ""} -> head
      {head, _rest} -> head <> "\n[truncated at #{max} characters]"
    end
  end

  defp capped_value(value, _state), do: value

  defp rect_expression(selector) do
    "(() => { const el = document.querySelector(#{Jason.encode!(selector)}); " <>
      "if (!el) return null; const r = el.getBoundingClientRect(); " <>
      "return {x: Math.round(r.x), y: Math.round(r.y), " <>
      "width: Math.round(r.width), height: Math.round(r.height)}; })()"
  end

  # ── webmcp: the tools a page offers itself ─────────────────────────────────

  # The page-side contract, read on both spellings because the API renamed
  # `navigator.modelContext` to `document.modelContext` mid-flight. Both
  # declarations are CONSTANTS, exactly like @read_value_js and @submit_js
  # above: everything the model supplies arrives as an argument VALUE, never as
  # source text. A tool's schema is read under the WebMCP spelling
  # (`inputSchema`) and stringified in the page, so Elixir receives one type.
  @webmcp_list_js """
  async function(maxTools) {
    const mc = this.modelContext ?? navigator.modelContext;
    if (!mc) { return {ok: false, error: "unavailable"}; }
    const tools = await mc.getTools();
    return {ok: true, tools: tools.slice(0, maxTools).map((t) => ({
      name: String(t.name),
      description: String(t.description ?? ""),
      input_schema: JSON.stringify(t.inputSchema ?? null),
      annotations: JSON.stringify(t.annotations ?? null)
    }))};
  }
  """

  # `JSON.stringify(undefined)` is `undefined`, and CDP's returnByValue drops an
  # undefined property — so a tool that returns nothing would arrive as a reply
  # with no `result` at all, and be reported as "no tool ran" AFTER it ran. The
  # guard below keeps that inside the page, where the undefined is observable.
  # The input travels as JSON text, one type from Elixir, and is parsed in the
  # page: `executeTool` takes the input as an object, and Chrome refuses a
  # string there ("parameter 2 is not of type 'object'") before any tool runs.
  @webmcp_call_js """
  async function(name, inputJson, maxTools) {
    const mc = this.modelContext ?? navigator.modelContext;
    if (!mc) { return {ok: false, error: "unavailable"}; }
    const tools = await mc.getTools();
    const tool = tools.find((t) => t.name === name);
    if (!tool) {
      return {ok: false, error: "unknown_tool",
              tools: tools.slice(0, maxTools).map((t) => String(t.name))};
    }
    const out = await mc.executeTool(tool, JSON.parse(inputJson));
    const text = typeof out === "string" ? out : JSON.stringify(out);
    return {ok: true, result: text === undefined ? "null" : text};
  }
  """

  @webmcp_group "fermix_webmcp"

  defp webmcp_page(args, tab, state) do
    with {:ok, plan} <- webmcp_plan(args, state.config) do
      run_webmcp(plan, tab, state)
    end
  end

  # `op` is validated HERE, after `read_page/3`, not before it: every advertised
  # action must refuse a policy-blocked page, and the invariant walk in
  # `profile_server_guards_test` calls this one with no arguments at all.
  # `FermixCore.Browser.validate_args/2` is what teaches the model which
  # argument it is missing; this is the floor under a direct call.
  defp webmcp_plan(%{"op" => "list"}, config) do
    limits = Config.webmcp_limits()

    {:ok,
     %{
       op: "list",
       name: nil,
       declaration: @webmcp_list_js,
       arguments: [%{value: limits.tools}],
       timeout_ms: config.action_timeout_ms
     }}
  end

  defp webmcp_plan(%{"op" => "call", "name" => name} = args, config)
       when is_binary(name) and name != "" do
    with {:ok, input_json} <- webmcp_input(Map.get(args, "input")) do
      {:ok, call_plan(name, input_json, Map.get(args, "timeout_ms"), config)}
    end
  end

  defp webmcp_plan(_args, _config) do
    {:error,
     Error.new(
       "missing_arg",
       ~s(webmcp requires `op`: "list" to see the tools this page offers, or "call" with ) <>
         "`name` (and optionally `input`, an object of the tool's named arguments) to run one."
     )}
  end

  defp call_plan(name, input_json, requested_timeout, config) do
    limits = Config.webmcp_limits()

    %{
      op: "call",
      name: name,
      declaration: @webmcp_call_js,
      arguments: [%{value: name}, %{value: input_json}, %{value: limits.tools}],
      timeout_ms: bounded(requested_timeout, config.action_timeout_ms, limits.call_max_ms)
    }
  end

  defp webmcp_input(nil), do: {:ok, "{}"}
  defp webmcp_input(input) when is_map(input), do: {:ok, Jason.encode!(input)}

  defp webmcp_input(_input) do
    {:error,
     Error.new("invalid_arg", "webmcp `input` must be an object of the tool's named arguments")}
  end

  # The page handle is opened here and released here, on EVERY path — a result,
  # a tool that threw, a call that never answered. `Runtime.evaluate` is what
  # mints it, so nothing before that can leak and nothing after it returns
  # without the release.
  defp run_webmcp(plan, tab, state) do
    outcome =
      with {:ok, object_id} <- document_handle(tab, state) do
        invoke_tool(plan, object_id, tab, state)
      end

    release_object_group(tab, state)
    webmcp_reply(plan, outcome, tab, state)
  end

  # `document` with no returnByValue yields a handle in the page's MAIN world,
  # which is where the model context lives.
  defp document_handle(tab, state) do
    params = %{expression: "document", objectGroup: @webmcp_group}

    case command(state, "Runtime.evaluate", params, tab.session_id) do
      {:ok, %{"result" => %{"objectId" => object_id}}} -> {:ok, object_id}
      {:ok, reply} -> {:error, webmcp_unexpected(reply, :no_tool_ran)}
      {:error, %Error{code: "cdp_timeout"}} -> {:error, page_unresponsive()}
      {:error, %Error{} = error} -> {:error, error}
    end
  end

  # Kept distinct from `webmcp_timeout`: the page never handed over the document
  # handle, so nothing was called and there is nothing that may still complete.
  # A bare `cdp_timeout: Runtime.evaluate` names no next move.
  defp page_unresponsive do
    Error.new(
      "cdp_timeout",
      "The page did not answer while Fermix was reaching for its WebMCP tools, so no tool ran. " <>
        "Take the action again."
    )
  end

  defp invoke_tool(plan, object_id, tab, state) do
    params = %{
      objectId: object_id,
      functionDeclaration: plan.declaration,
      arguments: plan.arguments,
      awaitPromise: true,
      returnByValue: true
    }

    case command(state, "Runtime.callFunctionOn", params, tab.session_id, plan.timeout_ms) do
      {:ok, reply} -> {:ok, reply}
      {:error, %Error{code: "cdp_timeout"}} -> {:error, webmcp_timeout(plan)}
      {:error, %Error{} = error} -> {:error, error}
    end
  end

  # Rule 4's other half: a failed release is logged, never swallowed, and never
  # allowed to replace the tool's own answer — the handles die with the document
  # in any case.
  defp release_object_group(tab, state) do
    params = %{objectGroup: @webmcp_group}

    case command(state, "Runtime.releaseObjectGroup", params, tab.session_id) do
      {:ok, _result} ->
        :ok

      {:error, error} ->
        Logger.warning("browser webmcp: releasing the page handle failed: #{inspect(error)}")
    end
  end

  defp webmcp_reply(_plan, {:error, %Error{} = error}, _tab, _state), do: {:error, error}

  # A CDP reply can succeed and STILL carry exceptionDetails; `runtime_value/1`
  # would hide it and report the tool's `undefined` as a result.
  defp webmcp_reply(plan, {:ok, %{"exceptionDetails" => details}}, _tab, _state)
       when is_map(details) do
    {:error, webmcp_tool_threw(details, plan)}
  end

  defp webmcp_reply(plan, {:ok, reply}, tab, state) do
    webmcp_outcome(plan, runtime_value(reply), tab, state)
  end

  defp webmcp_outcome(%{op: "list"}, %{"ok" => true, "tools" => tools} = value, tab, state)
       when is_list(tools) do
    if Enum.all?(tools, &is_map/1),
      do: webmcp_list_result(tools, tab, state),
      else: {:error, webmcp_unexpected(value, :no_tool_called)}
  end

  defp webmcp_outcome(%{op: "call", name: name}, %{"ok" => true, "result" => text}, tab, state)
       when is_binary(text) do
    webmcp_call_result(name, text, tab, state)
  end

  defp webmcp_outcome(_plan, %{"ok" => false, "error" => "unavailable"}, _tab, _state) do
    {:error, webmcp_unavailable()}
  end

  defp webmcp_outcome(
         %{name: name},
         %{"ok" => false, "error" => "unknown_tool", "tools" => names},
         _tab,
         _state
       )
       when is_list(names) do
    {:error, webmcp_unknown_tool(name, names)}
  end

  defp webmcp_outcome(plan, value, _tab, _state),
    do: {:error, webmcp_unexpected(value, unexpected_effect(plan))}

  # After a `call` the tool may already have run and only its RESULT be
  # unreadable — telling the model nothing ran is what sends it into a second
  # mutation. Before the call, and for `list`, nothing was invoked.
  defp unexpected_effect(%{op: "call"}), do: :may_have_run
  defp unexpected_effect(%{op: "list"}), do: :no_tool_called

  defp webmcp_list_result(tools, tab, state) do
    limits = Config.webmcp_limits()
    listed = tools |> Enum.take(limits.tools) |> Enum.map(&bounded_tool(&1, limits))
    {content, _truncated} = page_content(Jason.encode!(listed), state)

    result =
      tab
      |> webmcp_result_head()
      |> Map.merge(%{"tool_count" => length(listed), "content" => content})

    {:ok, result, state}
  end

  defp webmcp_call_result(name, text, tab, state) do
    {content, truncated} = page_content(text, state)

    result =
      tab
      |> webmcp_result_head()
      |> Map.merge(%{"tool" => name, "content" => content, "truncated" => truncated})

    {:ok, result, state}
  end

  defp webmcp_result_head(tab) do
    %{"ok" => true, "target" => tab.id, "url" => tab.url, "title" => tab.title}
  end

  # A tool list and a tool result are page bytes, so they are capped like a
  # snapshot is and carry the same delimiters — one shape, one bound, one
  # marking, for everything the model must read as data rather than instruction.
  defp page_content(text, state) do
    capped = capped_value(text, state)
    {Snapshot.boundary(capped), capped != text}
  end

  # Every field below is page-controlled text, and the page also chose how many
  # tools to return — so the count is bounded in Elixir as well as in the script.
  defp bounded_tool(tool, limits) when is_map(tool) do
    %{
      "name" => bounded_text(Map.get(tool, "name"), limits.name_chars),
      "description" => bounded_text(Map.get(tool, "description"), limits.description_chars),
      "input_schema" => bounded_text(Map.get(tool, "input_schema"), limits.schema_chars),
      "annotations" => bounded_text(Map.get(tool, "annotations"), limits.schema_chars)
    }
  end

  defp bounded_text(nil, _max), do: ""
  defp bounded_text(value, max) when is_binary(value), do: String.slice(value, 0, max)
  defp bounded_text(value, max), do: value |> inspect() |> String.slice(0, max)

  defp webmcp_unavailable do
    Error.new(
      "webmcp_unavailable",
      "This page offers no WebMCP tools. Read it with `snapshot` and drive it with `act`."
    )
  end

  # The API is still moving. An answer neither constant can produce means the
  # contract changed under us: say so with the value that arrived, rather than
  # guessing a second call against a shape that no longer holds. The claim about
  # the tool has to be true WHERE IT IS RAISED, which is what `effect` carries.
  defp webmcp_unexpected(value, effect) do
    Error.new(
      "webmcp_unavailable",
      "This page answered the WebMCP request in a shape Fermix does not recognise, " <>
        unexpected_sentence(effect),
      %{"reason" => bounded_inspect(value)}
    )
  end

  defp unexpected_sentence(:no_tool_ran),
    do: "so no tool ran. Read the page with `snapshot` and drive it with `act`."

  defp unexpected_sentence(:no_tool_called),
    do: "so no tool was called. Read the page with `snapshot` and drive it with `act`."

  defp unexpected_sentence(:may_have_run),
    do:
      "so the tool may have run and only its result could not be read. Read the page state " <>
        "with `snapshot` before calling it again."

  # Fermix's instruction comes FIRST and the page's own words LAST, inside the
  # content delimiters. `Tools.Browser.error_text/1` hands this message to the
  # model unwrapped, so a page-chosen fragment interpolated bare into it would
  # be the page writing a sentence in Fermix's voice.
  defp webmcp_unknown_tool(name, names) do
    Error.new(
      "webmcp_unknown_tool",
      "This page registers no WebMCP tool named #{inspect(name)}. Call one of the names below, " <>
        "or run `webmcp` with `op` \"list\" to see them again. The names the page registers " <>
        "follow as data:\n" <> Snapshot.boundary(registered_names(names))
    )
  end

  defp registered_names(names) do
    limits = Config.webmcp_limits()

    names
    |> Enum.take(limits.tools)
    |> Enum.map_join(", ", &bounded_text(&1, limits.name_chars))
    |> bounded_text(limits.description_chars)
  end

  defp webmcp_tool_threw(details, plan) do
    Error.new(
      "webmcp_tool_threw",
      "The page's WebMCP code threw, " <>
        threw_sentence(plan) <>
        " The page's own error text follows as data:\n" <>
        Snapshot.boundary(exception_text(details))
    )
  end

  # `getTools` throwing is not a tool with an unknown effect — nothing was
  # invoked, and saying otherwise sends the model looking for a change.
  defp threw_sentence(%{op: "call"}) do
    "so the tool may have run and its effect is unknown — read the page with `snapshot` " <>
      "before calling it again."
  end

  defp threw_sentence(%{op: "list"}) do
    "so no tool was called and the page's tools could not be listed. Read the page with " <>
      "`snapshot` and drive it with `act`."
  end

  defp exception_text(details) do
    details |> exception_source() |> bounded_text(Config.webmcp_limits().description_chars)
  end

  defp exception_source(%{"exception" => %{"description" => text}}) when is_binary(text), do: text
  defp exception_source(%{"text" => text}) when is_binary(text), do: text
  defp exception_source(details), do: bounded_inspect(details)

  defp webmcp_timeout(plan) do
    Error.new(
      "webmcp_timeout",
      "The page's WebMCP tool did not answer within #{plan.timeout_ms} ms. It may still " <>
        "complete — read the page with `snapshot` before calling it again."
    )
  end

  defp wait_for(args, state) do
    config = state.config
    timeout = bounded(Map.get(args, "timeout_ms"), config.wait_default_ms, config.wait_max_ms)
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_for(Map.get(args, "wait_until", "text"), args, state, deadline)
  end

  defp do_wait_for(wait_until, args, state, deadline) do
    with {:ok, matched?, state} <- wait_matched?(wait_until, args, state) do
      if matched?,
        do: {:ok, %{"ok" => true, "matched" => true, "wait_until" => wait_until}, state},
        else: continue_wait(wait_until, args, state, deadline)
    end
  end

  # The timeout keeps the state the polls built: each one went through the read
  # gate, which may have taken document responses out of the mailbox.
  defp continue_wait(wait_until, args, state, deadline) do
    if System.monotonic_time(:millisecond) >= deadline do
      {:error, Error.new("timeout", "wait timed out"), state}
    else
      Process.sleep(state.config.wait_poll_interval_ms)
      do_wait_for(wait_until, args, state, deadline)
    end
  end

  defp wait_matched?("text", %{"text" => text} = args, state) when is_binary(text) do
    with {:ok, result, state} <-
           handle_get(%{"field" => "text", "target" => args["target"]}, state) do
      {:ok, String.contains?(get_in(result, ["value"]) || "", text), state}
    end
  end

  defp wait_matched?("url", %{"text" => text} = args, state) when is_binary(text) do
    with {:ok, result, state} <-
           handle_get(%{"field" => "url", "target" => args["target"]}, state) do
      {:ok, String.contains?(get_in(result, ["value"]) || "", text), state}
    end
  end

  # `wait` re-gates on EVERY poll rather than once at entry: the loop runs for up
  # to `wait_max_ms`, and a boolean "did the text appear yet" served against a
  # page that drifted onto a private host mid-wait is a one-bit-per-poll read of
  # that page. The `text`/`url`/`load` modes inherit the gate through
  # `handle_get/2`; these two carry it themselves.
  defp wait_matched?("element", %{"ref" => ref} = args, state) when is_binary(ref) do
    read_page(args, state, fn tab, state ->
      with {:ok, _ref_data} <- ref_data(tab, ref, state) do
        {:ok, true, state}
      end
    end)
  end

  defp wait_matched?("element", %{"selector" => selector} = args, state)
       when is_binary(selector) do
    script = "Boolean(document.querySelector(#{Jason.encode!(selector)}))"

    read_page(args, state, fn tab, state ->
      with {:ok, result} <- evaluate(tab, script, state) do
        {:ok, runtime_value(result) == true, state}
      end
    end)
  end

  defp wait_matched?("load", args, state) do
    with {:ok, result, state} <-
           handle_get(%{"field" => "ready_state", "target" => args["target"]}, state) do
      {:ok, get_in(result, ["value"]) == "complete", state}
    end
  end

  defp wait_matched?(wait_until, _args, _state) do
    {:error, Error.new("invalid_action", "Unsupported wait_until value: #{inspect(wait_until)}")}
  end

  defp do_wait_download(state, deadline) do
    case next_download(state) do
      {:ok, result, state} -> {:ok, result, state}
      {:error, error, state} -> {:error, error, state}
      :none -> receive_download_event(state, deadline)
    end
  end

  # The timeout keeps the state this loop built: every event it took out of the
  # mailbox — a document response among them — is recorded there and nowhere else.
  defp receive_download_event(state, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if remaining == 0 do
      {:error, Error.new("timeout", @download_timeout), state}
    else
      receive do
        {:cdp_event, method, event} ->
          method
          |> record_event(event, state)
          |> do_wait_download(deadline)

        {_port, {:data, _data}} ->
          do_wait_download(state, deadline)

        {_port, {:exit_status, status}} ->
          _state = %{stop_runtime(state) | console: crash_entry(status, state)}
          {:error, Error.new("browser_closed", "Browser exited while waiting for a download")}
      after
        min(remaining, state.config.wait_poll_interval_ms) ->
          do_wait_download(state, deadline)
      end
    end
  end

  defp next_download(state) do
    state.downloads
    |> Map.values()
    |> Enum.filter(&reportable_download?(&1, state.reported_downloads))
    |> Enum.sort_by(&Map.get(&1, "completed_at", 0), :desc)
    |> List.first()
    |> case do
      nil -> :none
      download -> download_reply(download, mark_download_reported(state, download))
    end
  end

  defp reportable_download?(download, reported) do
    terminal_download?(download) and not MapSet.member?(reported, download["guid"])
  end

  # A download is reportable once it reaches a state the waiter has a verdict
  # for: Chrome said "completed", or the byte cap canceled it. A cancellation
  # from anywhere else stays invisible to the waiter, exactly as before.
  defp terminal_download?(%{"state" => "completed"}), do: true
  defp terminal_download?(%{"reason" => "download_too_large"}), do: true
  defp terminal_download?(%{"reason" => "download_too_large_cancel_failed"}), do: true
  defp terminal_download?(%{"reason" => "download_blocked"}), do: true
  defp terminal_download?(%{"reason" => "download_blocked_cancel_failed"}), do: true
  defp terminal_download?(_download), do: false

  defp download_reply(%{"reason" => "download_too_large"} = download, state) do
    {:error, download_too_large_error(download, state.config), state}
  end

  defp download_reply(%{"reason" => "download_too_large_cancel_failed"} = download, state) do
    {:error, cancel_failed_error(download, state.config), state}
  end

  defp download_reply(%{"reason" => "download_blocked"} = download, state) do
    {:error, download_blocked_error(download), state}
  end

  defp download_reply(%{"reason" => "download_blocked_cancel_failed"} = download, state) do
    {:error, download_blocked_cancel_failed_error(download), state}
  end

  defp download_reply(download, state), do: {:ok, download_result(download), state}

  defp download_blocked_error(download) do
    Error.new(
      "download_blocked",
      "Download refused by browser policy (#{download["policy_message"]}); " <>
        "whatever had landed was deleted",
      download_error_details(download)
    )
  end

  # Same distinction the byte ceiling draws: a refused cancel means the
  # transfer may still be writing the file that was just deleted.
  defp download_blocked_cancel_failed_error(download) do
    Error.new(
      "download_blocked_cancel_failed",
      "Download refused by browser policy (#{download["policy_message"]}) but the browser " <>
        "refused to cancel it; it may still be writing to disk. Close the tab or restart " <>
        "the browser profile",
      download_error_details(download)
    )
  end

  # Distinct from the clean refusal on purpose: here the ceiling did NOT hold.
  # Chrome rejected the cancel (or there was no live connection), so the
  # transfer may still be running and re-creating the file that was just
  # deleted. Collapsing this into the same sentence would send an operator
  # looking for a deleted partial that keeps reappearing.
  defp cancel_failed_error(download, %Config{download_max_bytes: max}) do
    Error.new(
      "download_too_large_cancel_failed",
      "Download exceeded the #{max} byte ceiling but the browser refused to cancel it; " <>
        "it may still be writing to disk. Close the tab or restart the browser profile",
      download_error_details(download)
    )
  end

  defp download_too_large_error(download, %Config{download_max_bytes: max}) do
    Error.new(
      "download_too_large",
      "Download exceeded the #{max} byte ceiling and was canceled; the partial file was deleted",
      download_error_details(download)
    )
  end

  defp download_error_details(download) do
    %{
      "guid" => download["guid"],
      "url" => download["url"],
      "suggested_filename" => download["suggested_filename"],
      "received_bytes" => download["received_bytes"],
      "total_bytes" => download["total_bytes"]
    }
  end

  defp mark_download_reported(state, download) do
    %{state | reported_downloads: MapSet.put(state.reported_downloads, download["guid"])}
  end

  defp download_result(download) do
    %{
      "ok" => true,
      "guid" => download["guid"],
      "path" => download["path"],
      "url" => download["url"],
      "suggested_filename" => download["suggested_filename"]
    }
  end

  defp refresh_targets(%{runtime: nil} = state), do: {:ok, state}

  # Nothing to enumerate: the granted tab was seeded at attach and is the whole
  # tab set until the grant ends.
  defp refresh_targets(%{caps: %{target_discovery: false}} = state), do: {:ok, state}

  defp refresh_targets(state) do
    with {:ok, %{"targetInfos" => infos}} <- command(state, "Target.getTargets", %{}) do
      targets = infos |> selectable_targets() |> Map.new(&target_entry/1)
      order = reconcile_order(state.tab_order, targets)
      # A gone tab's refs can never be clicked again; keeping its map only grows
      # state for the life of the profile (closes, evictions, crashes all funnel
      # through this refresh, so pruning here covers every removal path). The
      # observation record and the served-from watch are facts about the same
      # tab, so they are pruned on the same line — one lifecycle, not three.
      live = Map.keys(targets)
      ref_maps = Map.take(state.ref_maps, live)
      observations = Map.take(state.observations, live)
      served_from = Map.take(state.served_from, live)

      {:ok,
       %{
         state
         | targets: targets,
           recent: live_recent(state.recent, targets),
           tab_owner: Map.take(state.tab_owner, live),
           tab_order: order,
           ref_maps: ref_maps,
           observations: observations,
           served_from: served_from
       }}
    end
  end

  # Track tab age (oldest first) so the cap evicts the oldest. Drop ids whose
  # tabs are gone, then append any newly-seen tabs at the tail (newest). Leftover
  # tabs from a reattached crashed session are seen on the first refresh, before
  # any new `open`, so they sort oldest and get reaped first.
  defp reconcile_order(order, targets) do
    kept = Enum.filter(order, &Map.has_key?(targets, &1))
    seen = MapSet.new(kept)
    fresh = targets |> Map.keys() |> Enum.sort() |> Enum.reject(&MapSet.member?(seen, &1))
    kept ++ fresh
  end

  defp selectable_targets(infos) do
    infos = Enum.filter(infos, &track_target?/1)
    concrete = Enum.reject(infos, &about_blank_target?/1)

    case concrete do
      [] -> infos
      targets -> targets
    end
  end

  # Each conversation's tabs, pruned to the ones still open; a conversation
  # left with none drops out, so the map is bounded by the open tabs.
  defp live_recent(recent, targets) do
    recent
    |> Enum.map(fn {affinity, ids} ->
      {affinity, Enum.filter(ids, &Map.has_key?(targets, &1))}
    end)
    |> Enum.reject(fn {_affinity, ids} -> ids == [] end)
    |> Map.new()
  end

  # The granted tab is the whole tab set, and every call the grant serves acts
  # in it.
  defp resolve_tab(nil, %{caps: %{target_discovery: false}, targets: targets} = state)
       when map_size(targets) == 1 do
    resolve_tab(first_target_id(targets), state)
  end

  defp resolve_tab(nil, state) do
    case current_tab(state) do
      {:ok, tab, state} -> {:ok, tab, state}
      :none -> {:error, no_tab_error()}
    end
  end

  defp resolve_tab(id, state) when is_binary(id) do
    case Map.fetch(state.targets, id) do
      {:ok, tab} -> {:ok, tab, state}
      :error -> {:error, Error.new("target_not_found", "Browser target not found: #{id}")}
    end
  end

  # The caller's current tab: the last it opened or focused that is still open,
  # or the browser's one tab when nobody has opened any (see the moduledoc).
  defp current_tab(state) do
    case current_id(state) do
      nil -> unclaimed_tab(state)
      id -> {:ok, Map.fetch!(state.targets, id), state}
    end
  end

  defp current_id(state) do
    state.recent
    |> Map.get(state.affinity, [])
    |> Enum.find(&Map.has_key?(state.targets, &1))
  end

  defp unclaimed_tab(%{targets: targets} = state) when map_size(targets) == 1 do
    [{id, tab}] = Map.to_list(targets)

    if Map.has_key?(state.tab_owner, id),
      do: :none,
      else: {:ok, tab, claim(state, id)}
  end

  defp unclaimed_tab(_state), do: :none

  # The caller opened (or took) this tab: it is theirs, and their current one.
  defp claim(state, id),
    do: put_current(%{state | tab_owner: Map.put(state.tab_owner, id, state.affinity)}, id)

  defp put_current(state, id) do
    ids = [id | List.delete(Map.get(state.recent, state.affinity, []), id)]
    %{state | recent: Map.put(state.recent, state.affinity, ids)}
  end

  defp no_tab_error do
    Error.new(
      "no_tab",
      "This conversation has no tab open in this browser yet: `open` the page first. " <>
        "`tabs` lists every tab the browser has, and `target` names any of them."
    )
  end

  defp attach(%{attached: true} = tab, state), do: {:ok, tab, state}

  defp attach(%{session_id: session_id} = tab, state) when is_binary(session_id) do
    {:ok, tab, state}
  end

  defp attach(tab, %{caps: %{target_attach: false}} = state), do: attach_in_place(tab, state)

  defp attach(tab, state) do
    params = %{targetId: tab.target_id, flatten: true}

    with {:ok, %{"sessionId" => session_id}} <- command(state, "Target.attachToTarget", params) do
      tab = Map.put(tab, :session_id, session_id)
      state = put_in(state.targets[tab.id], tab)
      enable_page(tab, state)
      # A page target's main frame carries the target's own id.
      watch_network(tab, tab.target_id, state)
    end
  end

  # The extension is already attached — that is what the person's click did —
  # and every command addresses the tab rather than a session, so this only
  # turns on the domains the runtime reads.
  defp attach_in_place(tab, state) do
    tab = Map.put(tab, :attached, true)
    state = put_in(state.targets[tab.id], tab)
    enable_page(tab, state)

    with {:ok, frame_id} <- main_frame(tab, state) do
      watch_network(tab, frame_id, state)
    end
  end

  # The served-from watch: `Network` turned on for ONE session per tab, so the
  # browser reports the address each document of that tab's main frame was
  # served from (`record_event/3`). One per tab, not per session: sessions are
  # re-opened after every target refresh and never closed, and a watch on each
  # would repeat every network event once per session the tab ever had. Pruned
  # with the tab in `refresh_targets/1`. Chrome keeps no response body for it —
  # only a response's address is read, and the default buffers would hold every
  # body the tab loads, in the person's own browser for a granted tab. A watch
  # that cannot be turned on fails the attach, so a tab the served-from half
  # cannot judge is never read; its session is re-opened by the next call, as
  # after any refresh.
  defp watch_network(%{id: id} = tab, _frame_id, %{served_from: served} = state)
       when is_map_key(served, id),
       do: {:ok, tab, state}

  defp watch_network(tab, frame_id, state) do
    params = %{maxTotalBufferSize: 0, maxResourceBufferSize: 0}

    with {:ok, _} <- command(state, "Network.enable", params, tab.session_id) do
      {:ok, tab, put_in(state.served_from[tab.id], %{frame: frame_id, documents: %{}})}
    end
  end

  # A granted tab's main frame. Its target id is the browser's to know, not the
  # grant's, so the frame tree is asked, once, when the tab is attached.
  defp main_frame(tab, state) do
    case command(state, "Page.getFrameTree", %{}, tab.session_id) do
      {:ok, %{"frameTree" => %{"frame" => %{"id" => id}}}} when is_binary(id) ->
        {:ok, id}

      {:ok, other} ->
        {:error,
         Error.new(
           "cdp_error",
           "The tab's frame tree named no main frame: #{bounded_inspect(other)}"
         )}

      {:error, %Error{} = error} ->
        {:error, error}
    end
  end

  defp enable_page(tab, state) do
    command(state, "Page.enable", %{}, tab.session_id)
    command(state, "Runtime.enable", %{}, tab.session_id)
    # DOM domain is required for DOM.resolveNode (used to clear/replace a field
    # value and to read post-action receipts off the targeted node).
    command(state, "DOM.enable", %{}, tab.session_id)
    :ok
  end

  defp command(state, method, params, session_id \\ nil, timeout_ms \\ nil) do
    state.conn_mod.command(
      state.runtime.connection,
      method,
      params,
      session_id,
      timeout_ms || state.config.action_timeout_ms,
      state.config.cdp_response_grace_ms
    )
  end

  # Chrome's extension debugger exposes no `Browser` domain at all, so there is
  # no download behaviour to redirect: the person's own browser downloads where
  # it always does, and the `download` action says so rather than waiting.
  defp configure_downloads(%{caps: %{download_redirect: false}} = state), do: {:ok, state}

  defp configure_downloads(state) do
    dir = download_dir(state)
    params = %{behavior: "allowAndName", downloadPath: dir, eventsEnabled: true}

    with :ok <- File.mkdir_p(dir),
         {:ok, _} <- command(state, "Browser.setDownloadBehavior", params) do
      {:ok, state}
    else
      {:error, %Error{} = error} -> {:error, error}
      {:error, reason} -> {:error, Error.new("download_setup_failed", inspect(reason))}
    end
  end

  # THE navigation question, asked of every URL Chrome is about to be sent to or
  # has just committed to — `open`, `navigate`, the committed-URL recheck, a
  # download's source: the host rules, then, for a name, where its lookup says
  # it points. Chrome resolves the name again on its own, so this half is the
  # cheap early refusal, not the guarantee; the served-from half of
  # `document_verdict/3` is.
  defp navigation_verdict(url, state) do
    case Policy.validate_url(url, state.config) do
      {:ok, uri} -> resolved_verdict(uri, state)
      {:error, %Error{} = error} -> {:error, error, state}
    end
  end

  defp resolved_verdict(uri, state) do
    case Policy.resolution_host(uri, state.config) do
      {:ok, host} -> answers_verdict(uri, host, lookup(host, state))
      :none -> {:ok, uri, state}
    end
  end

  defp answers_verdict(uri, host, {answers, state}) do
    case Policy.answers_verdict(host, answers, state.config) do
      :ok -> {:ok, uri, state}
      {:error, %Error{} = error} -> {:error, error, state}
    end
  end

  # Once per host for the life of the runtime, a failed lookup included: a name
  # that does not resolve here is left to Chrome, which resolves it or fails on
  # its own, and a DNS-less host must not pay the lookup budget on every hop of
  # a flow. Full means cleared, not grown.
  defp lookup(host, %{resolved: resolved} = state) when is_map_key(resolved, host) do
    {Map.fetch!(resolved, host), state}
  end

  defp lookup(host, state) do
    answers = lookup_answers(host, state.resolver.(host))

    kept =
      if map_size(state.resolved) >= Config.address_limits().resolved_hosts,
        do: %{},
        else: state.resolved

    {answers, %{state | resolved: Map.put(kept, host, answers)}}
  end

  defp lookup_answers(_host, {:ok, answers}) when is_list(answers), do: answers

  defp lookup_answers(host, {:error, reason}) do
    Logger.debug("browser: #{host} did not resolve for the address check: #{inspect(reason)}")
    []
  end

  defp track_target?(%{"type" => type, "url" => url}) when type in @page_types do
    # Drop browser-internal pages from the agent's tab set. `about:blank` is not
    # internal: it is Chrome's startup page and an explicitly allowed URL. Stray
    # blank popups are filtered in selectable_targets/1 when a concrete page also
    # exists.
    not String.starts_with?(
      url || "",
      ["chrome://", "chrome-extension://", "devtools://"]
    )
  end

  defp track_target?(_info), do: false

  defp about_blank_target?(%{"url" => url}), do: String.trim(url || "") == "about:blank"

  defp target_entry(info) do
    id = tab_id(info["targetId"])

    {id,
     %{
       id: id,
       target_id: info["targetId"],
       session_id: nil,
       url: info["url"] || "",
       title: info["title"] || "",
       type: info["type"] || "page"
     }}
  end

  defp granted_tab_row(state) do
    with {:ok, tab, state} <- resolve_tab(nil, state),
         {:ok, tab, state} <- attach(tab, state) do
      {row, state} = live_row(tab, state)
      {:ok, %{"ok" => true, "tabs" => [row]}, state}
    end
  end

  # The verdict vocabulary `act` already reports under `page`: one word for what
  # the read policy said, and nothing of the page beside it when it said no.
  defp live_row(tab, state) do
    case live_page(tab, state) do
      {:ok, live, state} -> {tab_result(live), state}
      {:error, %Error{code: code}, state} -> {refused_row(tab, code), state}
      {:error, %Error{code: code}} -> {refused_row(tab, code), state}
    end
  end

  defp refused_row(tab, code), do: %{"id" => tab.id, "target" => tab.id, "page" => code}

  # Every tab, each marked with whether the caller's conversation opened it.
  defp tab_values(state) do
    state.targets
    |> Map.values()
    |> Enum.sort_by(& &1.id)
    |> Enum.map(fn tab ->
      tab
      |> tab_result()
      |> Map.put("this_conversation", Map.fetch(state.tab_owner, tab.id) == {:ok, state.affinity})
    end)
  end

  defp tab_result(tab) do
    %{
      "id" => tab.id,
      "target" => tab.id,
      "url" => tab.url,
      "title" => tab.title,
      "type" => tab.type
    }
  end

  defp snapshot_result(tab, rendered) do
    %{
      "ok" => true,
      "target" => tab.id,
      "url" => tab.url,
      "title" => tab.title,
      # "loading"/"interactive" tells the model a thin snapshot is a page still
      # building, not a page with nothing on it — wait, don't conclude.
      "ready_state" => Map.get(tab, :ready_state),
      # The text already names every control as `@ref [role] "name"`; a `refs`
      # array beside it made the model pay for each name twice on every later
      # call of the turn. The ref map stays server-side, in `state.ref_maps`.
      "snapshot" => rendered.text,
      "truncated" => rendered.truncated
    }
  end

  # Scroll first (a no-op when already visible): a ref below the fold clicked at
  # its box-model center dispatches into nothing and reports success — the box is
  # read only AFTER the element is actually on screen.
  defp ref_box(tab, ref, state) do
    with {:ok, ref_data} <- ref_data(tab, ref, state),
         {:ok, _} <-
           command(
             state,
             "DOM.scrollIntoViewIfNeeded",
             %{backendNodeId: ref_data.backend_node_id},
             tab.session_id
           ),
         {:ok, %{"model" => %{"content" => points}}} <-
           command(
             state,
             "DOM.getBoxModel",
             %{backendNodeId: ref_data.backend_node_id},
             tab.session_id
           ) do
      {:ok, center(points)}
    else
      {:error, error} -> {:error, no_box_hint(ref, error)}
    end
  end

  # CDP's "Could not compute box model" means the node has no rendered box —
  # on real pages almost always a visually-hidden styled input (custom radio/
  # checkbox, the lichess time-control pattern) whose visible, clickable thing
  # is its LABEL. Name that recovery; the raw CDP text sends the model into a
  # retry loop on the same unclickable ref (observed live, twice).
  defp no_box_hint(ref, %Error{message: message} = error) do
    if message =~ "box model" do
      Error.new(
        "no_rendered_box",
        "#{ref} has no rendered box — it is likely a visually-hidden styled input " <>
          "(custom radio/checkbox). Click its visible LABEL ref from the snapshot " <>
          "instead, or use kind=click_coords with CSS-viewport x,y (from `get " <>
          "field=rect` — NOT raw pixels off a screenshot, which are device pixels; " <>
          "divide those by the screenshot's device_pixel_ratio).",
        error.details
      )
    else
      error
    end
  end

  defp no_box_hint(_ref, error), do: error

  defp ref_data(_tab, ref, _state) when not is_binary(ref),
    do:
      {:error, Error.new("invalid_arg", "`ref` must be an element ref from the latest snapshot.")}

  defp ref_data(tab, ref, state) do
    case get_in(state.ref_maps, [tab.id, Snapshot.ref_key(ref)]) do
      nil ->
        {:error,
         Error.new(
           "stale_ref",
           "Element ref is stale or unknown: #{ref}. Refs belong to the snapshot they " <>
             "came from, and the page has changed since. Take a fresh `snapshot` and use " <>
             "a ref from it."
         )}

      data ->
        {:ok, data}
    end
  end

  defp center([x1, y1, _x2, _y2, x3, y3 | _rest]), do: %{x: (x1 + x3) / 2, y: (y1 + y3) / 2}
  defp center(_points), do: %{x: 0, y: 0}

  defp mouse_click(state, session_id, x, y) do
    with {:ok, _} <- mouse_event(state, session_id, "mousePressed", x, y),
         {:ok, _} <- mouse_event(state, session_id, "mouseReleased", x, y) do
      :ok
    end
  end

  defp mouse_event(state, session_id, type, x, y) do
    command(
      state,
      "Input.dispatchMouseEvent",
      %{type: type, x: x, y: y, button: "left", clickCount: 1},
      session_id
    )
  end

  defp key_event(state, session_id, key) do
    params = key_params(key, "keyDown")

    with {:ok, _} <- command(state, "Input.dispatchKeyEvent", params, session_id) do
      command(state, "Input.dispatchKeyEvent", key_params(key, "keyUp"), session_id)
    end
  end

  defp key_params("Enter", type), do: control_key(type, "Enter", "Enter", 13)
  defp key_params("Escape", type), do: control_key(type, "Escape", "Escape", 27)
  defp key_params("Tab", type), do: control_key(type, "Tab", "Tab", 9)
  defp key_params("Backspace", type), do: control_key(type, "Backspace", "Backspace", 8)
  defp key_params("Delete", type), do: control_key(type, "Delete", "Delete", 46)
  defp key_params("ArrowLeft", type), do: control_key(type, "ArrowLeft", "ArrowLeft", 37)
  defp key_params("ArrowUp", type), do: control_key(type, "ArrowUp", "ArrowUp", 38)
  defp key_params("ArrowRight", type), do: control_key(type, "ArrowRight", "ArrowRight", 39)
  defp key_params("ArrowDown", type), do: control_key(type, "ArrowDown", "ArrowDown", 40)

  defp key_params(key, type) when is_binary(key) and byte_size(key) == 1 do
    codepoint = key |> String.to_charlist() |> hd()
    %{type: type, key: key, text: text_for_type(key, type), windowsVirtualKeyCode: codepoint}
  end

  defp key_params(key, type), do: %{type: type, key: key}

  defp control_key("keyUp", key, code, virtual_code) do
    %{
      type: "keyUp",
      key: key,
      code: code,
      windowsVirtualKeyCode: virtual_code,
      nativeVirtualKeyCode: virtual_code
    }
  end

  defp control_key(type, key, code, virtual_code) do
    %{
      type: type,
      key: key,
      code: code,
      windowsVirtualKeyCode: virtual_code,
      nativeVirtualKeyCode: virtual_code,
      text: control_text(key),
      unmodifiedText: control_text(key)
    }
  end

  defp control_text("Enter"), do: "\r"
  defp control_text("Tab"), do: "\t"
  defp control_text(_key), do: ""

  defp text_for_type(_key, "keyUp"), do: ""
  defp text_for_type(key, _type), do: key

  defp evaluate(tab, expression, state, timeout_ms \\ nil) do
    params = %{expression: expression, returnByValue: true}
    command(state, "Runtime.evaluate", params, tab.session_id, timeout_ms)
  end

  defp runtime_value(%{"result" => %{"value" => value}}), do: value
  defp runtime_value(%{"result" => %{"description" => value}}), do: value
  defp runtime_value(other), do: other

  defp storage_expression("session", key, value), do: storage_js("sessionStorage", key, value)
  defp storage_expression(_store, key, value), do: storage_js("localStorage", key, value)

  defp storage_js(store, nil, nil), do: "JSON.stringify(Object.assign({}, #{store}))"
  defp storage_js(store, key, nil), do: "#{store}.getItem(#{Jason.encode!(key)})"

  defp storage_js(store, key, value) do
    "#{store}.setItem(#{Jason.encode!(key)}, #{Jason.encode!(value)}); true"
  end

  defp get_expression("url"), do: "location.href"
  defp get_expression("title"), do: "document.title"
  defp get_expression("html"), do: "document.documentElement.outerHTML"
  defp get_expression("text"), do: "document.body ? document.body.innerText : ''"
  defp get_expression("count"), do: "document.querySelectorAll('*').length"
  defp get_expression("ready_state"), do: "document.readyState"
  defp get_expression(_field), do: "document.body ? document.body.innerText : ''"

  defp bounded(value, _default, max) when is_integer(value) and value > 0, do: min(value, max)
  defp bounded(_value, default, _max), do: default

  defp write_artifact(state, kind, extension, bytes) do
    dir = artifact_dir(state, kind)
    path = Path.join(dir, "#{System.unique_integer([:positive, :monotonic])}.#{extension}")

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(path, bytes) do
      {:ok, path}
    else
      {:error, reason} -> {:error, Error.new("artifact_write_failed", inspect(reason))}
    end
  end

  defp artifact_dir(state, kind) do
    Path.join([
      Map.fetch!(ConfigStore.workspace_paths(), :browser),
      "artifacts",
      state.owner_key,
      kind
    ])
  end

  defp download_dir(state) do
    Path.join([
      Map.fetch!(ConfigStore.workspace_paths(), :browser),
      "downloads",
      state.owner_key
    ])
  end

  defp runtime_field(%{runtime: nil}, _key), do: nil
  defp runtime_field(%{runtime: runtime}, key), do: Map.get(runtime, key)
  defp running?(%{runtime: nil}), do: false
  defp running?(_state), do: true

  defp stop_runtime(%{runtime: nil} = state), do: state

  defp stop_runtime(state) do
    close_connection(state.runtime, state.conn_mod)
    state.launcher.stop(state.runtime, state.config)

    # The observation marks go with the ref maps, here as in `refresh_targets/1`:
    # they are the same fact about the same tabs, and a mark that outlived the
    # browser would have a restarted profile compare a fresh page against a
    # snapshot nobody in this session was ever shown. The served-from watches
    # and the lookups are the runtime's too: a restarted browser has neither.
    %{
      state
      | runtime: nil,
        targets: %{},
        recent: %{},
        tab_owner: %{},
        tab_order: [],
        ref_maps: %{},
        observations: %{},
        served_from: %{},
        resolved: %{}
    }
  end

  defp close_connection(%{connection: pid}, conn_mod) when is_pid(pid), do: conn_mod.close(pid)
  defp close_connection(_runtime, _conn_mod), do: :ok

  defp crash_entry(status, state) do
    entry = %{"type" => "browser_exit", "status" => status}
    Enum.take([entry | state.console], state.config.console_buffer_limit)
  end

  defp record_event("Runtime.consoleAPICalled", event, state) do
    entry = %{
      "type" => get_in(event, ["params", "type"]),
      "args" => get_in(event, ["params", "args"]) || []
    }

    %{state | console: Enum.take([entry | state.console], state.config.console_buffer_limit)}
  end

  defp record_event("Runtime.exceptionThrown", event, state) do
    details = get_in(event, ["params", "exceptionDetails"]) || %{}
    entry = %{"type" => "exception", "text" => Map.get(details, "text"), "details" => details}
    %{state | console: Enum.take([entry | state.console], state.config.console_buffer_limit)}
  end

  defp record_event("Page.javascriptDialogOpening", event, state) do
    dialog = Map.get(event, "params", %{})
    %{state | dialogs: Enum.take([dialog | state.dialogs], state.config.dialog_buffer_limit)}
  end

  defp record_event("Browser.downloadWillBegin", event, state) do
    params = Map.get(event, "params", %{})
    guid = Map.get(params, "guid")
    path = if is_binary(guid), do: Path.join(download_dir(state), guid), else: nil

    download = %{
      "guid" => guid,
      "url" => Map.get(params, "url"),
      "suggested_filename" => Map.get(params, "suggestedFilename"),
      "path" => path,
      "state" => "in_progress"
    }

    {download, state} = vet_download_source(download, state)
    %{state | downloads: Map.put(state.downloads, guid, download)}
  end

  # A main-frame document of a watched tab: the address it was served from, kept
  # under its url without the fragment (the one part of `location.href` a
  # response never carries). A response that names no address — a cache or
  # service-worker answer, an empty string — leaves what an earlier one recorded
  # for that url, and the read gate still has the name's lookup.
  defp record_event(
         "Network.responseReceived",
         %{"params" => %{"type" => "Document", "frameId" => frame_id} = params},
         state
       ) do
    with {:ok, tab_id} <- watched_tab(frame_id, state),
         {:ok, key, address} <- served_document(params["response"]) do
      update_in(state.served_from[tab_id].documents, &remember_served(&1, key, address))
    else
      :none -> state
    end
  end

  defp record_event("Browser.downloadProgress", event, state) do
    params = Map.get(event, "params", %{})
    guid = Map.get(params, "guid")

    download =
      Map.get(state.downloads, guid, %{
        "guid" => guid,
        "path" => Path.join(download_dir(state), guid)
      })

    download =
      download
      |> merge_download_progress(params)
      |> enforce_download_cap(state)

    %{state | downloads: Map.put(state.downloads, guid, download)}
  end

  defp record_event(_method, _event, state), do: state

  defp watched_tab(frame_id, state) do
    Enum.find_value(state.served_from, :none, fn
      {tab_id, %{frame: ^frame_id}} -> {:ok, tab_id}
      _other -> nil
    end)
  end

  defp served_document(%{"url" => url, "remoteIPAddress" => address})
       when is_binary(url) and is_binary(address) and address != "" do
    case remote_address(address) do
      {:ok, ip} ->
        {:ok, document_key(url), ip}

      {:error, _unparsable} ->
        Logger.warning(
          "browser: a document from #{URI.parse(url).host} named a serving address " <>
            "that does not parse: #{bounded_inspect(address)}"
        )

        :none
    end
  end

  defp served_document(_response), do: :none

  # CDP writes an IPv6 remote address in brackets.
  defp remote_address(address) do
    address
    |> String.trim_leading("[")
    |> String.trim_trailing("]")
    |> String.to_charlist()
    |> :inet.parse_address()
  end

  defp document_key(url), do: url |> String.split("#", parts: 2) |> hd()

  defp remember_served(documents, key, address) do
    kept =
      if map_size(documents) >= Config.address_limits().served_documents,
        do: %{},
        else: documents

    Map.put(kept, key, address)
  end

  # The read verdicts run inside a request, while the events Chrome sent during
  # it wait in the mailbox — and a navigation's document response is always
  # among them, because Chrome reports it before it answers anything asked of
  # the new page. So before a verdict the main-frame document responses already
  # delivered are taken out and recorded; every other event keeps its place for
  # `handle_info/2`. Bounded: past the cap the page is committing documents
  # faster than they are read, and the read is refused as not yet checkable
  # rather than judged on what arrived first.
  defp absorb_documents(state) do
    frames = Map.new(state.served_from, fn {tab_id, %{frame: frame}} -> {frame, tab_id} end)
    absorb_documents(state, frames, Config.address_limits().pending_documents)
  end

  defp absorb_documents(state, _frames, 0), do: {:error, documents_pending(), state}

  defp absorb_documents(state, frames, budget) do
    receive do
      {:cdp_event, "Network.responseReceived" = method,
       %{"params" => %{"type" => "Document", "frameId" => frame}} = event}
      when is_map_key(frames, frame) ->
        absorb_documents(record_event(method, event, state), frames, budget - 1)
    after
      0 -> {:ok, state}
    end
  end

  # `read_url_unavailable` on purpose: the same cause — the page is still
  # moving — and the same fix, so the model retries rather than concluding the
  # host is forbidden.
  defp documents_pending do
    Error.new(
      "read_url_unavailable",
      "The page is still loading new documents faster than the browser read policy can " <>
        "check where they came from, so the read was refused. Take the action again.",
      %{"reason" => "documents_pending"}
    )
  end

  defp merge_download_progress(download, params) do
    download
    |> Map.put("state", Map.get(params, "state"))
    |> Map.put("received_bytes", Map.get(params, "receivedBytes"))
    |> Map.put("total_bytes", Map.get(params, "totalBytes"))
    |> maybe_completed_at(Map.get(params, "state"))
  end

  defp maybe_completed_at(download, "completed") do
    Map.put(download, "completed_at", System.monotonic_time(:millisecond))
  end

  defp maybe_completed_at(download, _state), do: download

  # This handler is the ONLY place a download's byte count is observed: Chrome
  # streams straight to disk, so without a ceiling here the transfer is bounded
  # only by the volume. The declared size counts as well as the received one, so
  # an honest Content-Length is refused before the bytes land; a lying or absent
  # one is caught by the received count on the next progress tick.
  #
  # Idempotence keys on "reason", NOT on "state": `merge_download_progress/2`
  # runs first in this pipeline and unconditionally rewrites "state" from the
  # CDP params, so a `"canceled"` guard could never match while Chrome kept
  # emitting inProgress ticks for an already-canceled download. Every tick
  # re-entered the cancel path, re-issuing a BLOCKING CDP command (up to
  # `action_timeout_ms` + grace) from inside `handle_info/2` and re-running
  # `File.rm`. Nothing in the progress params carries "reason".
  # Any recorded reason means a terminal verdict already stands — the cap's
  # own, or the source-policy block — and must not be re-entered or rewritten.
  defp enforce_download_cap(%{"reason" => _terminal} = download, _state), do: download

  defp enforce_download_cap(download, state) do
    if over_download_cap?(download, state.config) do
      cancel_oversized_download(download, state)
    else
      download
    end
  end

  defp over_download_cap?(download, %Config{download_max_bytes: max}) do
    byte_count(Map.get(download, "received_bytes")) > max or
      byte_count(Map.get(download, "total_bytes")) > max
  end

  defp byte_count(value) when is_number(value), do: value
  defp byte_count(_value), do: 0

  # Cancel, delete the partial, and rewrite the record so the waiter reports the
  # cap hit instead of blocking until its timeout on a download that will never
  # complete. `completed_at` is the terminal-state stamp the waiter sorts on.
  # The read gate's one side door: Chrome performs a download NAVIGATION
  # without PNA/CORS protections and streams the bytes into the workspace,
  # where file tools read them — so an allowed public page could otherwise
  # pull `http://192.168.1.1/config.bin` past every host rule. The source URL
  # is vetted the moment Chrome announces it. Page-local schemes (blob:,
  # data:, filesystem:) stay allowed: their bytes come from a document the
  # navigation gate already admitted, not from a new network fetch.
  defp vet_download_source(download, state) do
    case download_source_verdict(Map.get(download, "url"), state) do
      {:ok, state} ->
        {download, state}

      {:error, %Error{} = policy_error, state} ->
        {block_refused_download(download, policy_error, state), state}
    end
  end

  defp download_source_verdict(url, state) when is_binary(url) do
    case URI.parse(url).scheme do
      scheme when scheme in ["blob", "data", "filesystem"] -> {:ok, state}
      _network -> network_download_verdict(url, state)
    end
  end

  # CDP always names the source; a download without one cannot be vetted, and
  # unvettable means refused, not waved through.
  defp download_source_verdict(_missing, state) do
    {:error, Error.new("navigation_blocked", "Download announced no source URL to vet"), state}
  end

  defp network_download_verdict(url, state) do
    case navigation_verdict(url, state) do
      {:ok, _uri, state} -> {:ok, state}
      {:error, %Error{} = error, state} -> {:error, error, state}
    end
  end

  # Mirrors `cancel_oversized_download/2`: cancel, delete whatever landed, and
  # mark the record terminal under a sticky "reason" so later progress ticks
  # cannot re-enter this path and the waiter reports the policy refusal.
  defp block_refused_download(download, %Error{} = policy_error, state) do
    outcome = send_cancel_download(Map.get(download, "guid"), state)
    delete_partial_download(Map.get(download, "path"))

    download
    |> Map.merge(blocked_outcome(outcome))
    |> Map.put("policy_message", policy_error.message)
    |> Map.put("completed_at", System.monotonic_time(:millisecond))
  end

  defp blocked_outcome(:ok), do: %{"state" => "canceled", "reason" => "download_blocked"}

  defp blocked_outcome({:error, _reason}),
    do: %{"state" => "canceled", "reason" => "download_blocked_cancel_failed"}

  defp cancel_oversized_download(download, state) do
    outcome = send_cancel_download(Map.get(download, "guid"), state)
    delete_partial_download(Map.get(download, "path"))

    download
    |> Map.merge(cancel_outcome(outcome))
    |> Map.put("completed_at", System.monotonic_time(:millisecond))
  end

  # A refused cancel is not a cancel: Chrome keeps streaming to disk, so
  # reporting the ceiling as enforced would be a lie about the one thing this
  # path exists to guarantee. Both outcomes still set `reason`, because `reason`
  # is also the sticky one-shot flag `enforce_download_cap/2` matches on — an
  # outcome that left it unset would re-enter this path on every later progress
  # tick, re-issuing a blocking CDP command from inside `handle_info/2`.
  defp cancel_outcome(:ok) do
    %{"state" => "canceled", "reason" => "download_too_large"}
  end

  defp cancel_outcome({:error, _reason}) do
    %{"state" => "canceled", "reason" => "download_too_large_cancel_failed"}
  end

  defp send_cancel_download(guid, %{runtime: %{connection: pid}} = state)
       when is_binary(guid) and is_pid(pid) do
    case command(state, "Browser.cancelDownload", %{guid: guid}) do
      {:ok, _result} ->
        :ok

      {:error, %Error{} = error} ->
        Logger.warning("browser: cancelDownload failed for #{guid}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp send_cancel_download(guid, _state) do
    Logger.warning(
      "browser: cannot cancel oversized download #{inspect(guid)} — no live CDP connection"
    )

    {:error, :no_connection}
  end

  defp delete_partial_download(path) when is_binary(path) do
    case File.rm(path) do
      :ok ->
        :ok

      # Chrome may not have created the file under this name yet; a missing
      # partial is the outcome the delete was after. Anything else is reported.
      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Logger.warning("browser: could not delete oversized download #{path}: #{inspect(reason)}")
    end
  end

  defp delete_partial_download(_path), do: :ok

  defp emit(context, event, state, data) do
    data =
      Map.merge(data, %{
        "event" => event,
        "profile" => state.profile_name,
        "owner" => state.owner_key
      })

    Trace.record(:agent_event, Map.get(context, :agent_name, "browser"), data)
  end

  defp first_target_id(targets), do: targets |> Map.keys() |> Enum.sort() |> List.first()

  defp tab_id(target_id) do
    digest = :crypto.hash(:sha256, target_id) |> Base.encode16(case: :lower)
    "tab_" <> binary_part(digest, 0, 8)
  end
end
