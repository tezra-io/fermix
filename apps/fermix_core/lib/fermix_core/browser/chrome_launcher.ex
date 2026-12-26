defmodule FermixCore.Browser.ChromeLauncher do
  @moduledoc false

  alias FermixCore.Browser.Config
  alias FermixCore.Browser.Error
  alias FermixCore.Browser.Scope
  alias FermixCore.Meetings.BrowserInstall
  alias FermixCore.Net.Egress

  # Every candidate carries the name a person knows it by, which is what a
  # settings row and a Doctor row show: a path never crosses the management
  # wire. The lists are in search order.
  @mac_apps [
    {"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", "Google Chrome"},
    {"/Applications/Chromium.app/Contents/MacOS/Chromium", "Chromium"},
    {"/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary",
     "Google Chrome Canary"}
  ]
  @path_names [
    {"google-chrome-stable", "Google Chrome"},
    {"google-chrome", "Google Chrome"},
    {"chromium", "Chromium"},
    {"chromium-browser", "Chromium"},
    {"chrome", "Chrome"}
  ]
  @configured_label "The configured browser"
  @downloaded_label "Google Chrome for Testing"
  @missing_sentence "No Chrome or Chromium is installed."

  @type executable :: %{path: String.t(), label: String.t()}

  @doc """
  Launches Chrome for a profile and waits, up to `launch_timeout_ms`, until its
  CDP endpoint answers. A Chrome that never answers is stopped before the error
  returns. `opts` carries one test seam, `now`: the clock that timeout is
  measured on, in milliseconds.
  """
  @spec start(Config.t(), map(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def start(%Config{} = config, profile, owner_key, profile_name, opts \\ [])
      when is_list(opts) do
    now = Keyword.get(opts, :now, fn -> System.monotonic_time(:millisecond) end)

    with {:ok, %{path: executable}} <- resolve(config, profile),
         {:ok, headless} <- headless(profile),
         {:ok, requested_port} <- requested_port(profile),
         profile_dir = Scope.profile_dir(owner_key, profile_name),
         :ok <- File.mkdir_p(profile_dir),
         :ok <- clear_devtools_port(profile_dir),
         {:ok, port_ref, os_pid} <- launch(executable, profile_dir, requested_port, headless) do
      ready_or_cleanup(config, now, requested_port, profile_dir, port_ref, os_pid, %{
        executable: executable,
        headless: headless,
        port: requested_port,
        port_ref: port_ref,
        os_pid: os_pid,
        profile_dir: profile_dir
      })
    end
  end

  @spec stop(map() | nil, Config.t()) :: :ok
  def stop(nil, %Config{}), do: :ok

  def stop(%{} = runtime, %Config{} = config) do
    kill_process(Map.get(runtime, :os_pid), config)
    safe_port_close(Map.get(runtime, :port_ref))
    :ok
  end

  @doc """
  Re-attach to a managed Chrome already running for this profile's
  `--user-data-dir`, if one exists and its CDP endpoint responds.

  Chrome allows only one instance per user-data-dir: spawning a second one with
  a different `--remote-debugging-port` makes Chrome forward to the existing
  instance ("Opening in existing browser session") and exit, so the new port
  never opens. Detecting the live instance by an EXACT user-data-dir match in
  the process list (capturing its real pid + port) lets us reuse it instead of
  failing — and keeps the pid so `stop` can still terminate it. Returns `:none`
  for non-managed profiles or when nothing is running for the dir.
  """
  @spec attach(Config.t(), map(), String.t(), String.t()) :: {:ok, map()} | :none
  def attach(%Config{} = config, %{mode: :managed}, owner_key, profile_name) do
    profile_dir = Scope.profile_dir(owner_key, profile_name)

    with {:ok, pid} <- running_pid_for_dir(profile_dir),
         {:ok, port} <- read_devtools_port(profile_dir),
         {:ok, ws_url} <- fetch_version(port, config) do
      {:ok,
       %{
         ws_url: ws_url,
         port: port,
         os_pid: pid,
         port_ref: nil,
         headless: nil,
         profile_dir: profile_dir,
         reused: true
       }}
    else
      _other -> :none
    end
  end

  def attach(%Config{}, _profile, _owner_key, _profile_name), do: :none

  @doc """
  The browser a profile launches: the first candidate that is an executable
  file, with the name a person knows it by.

  The search order is the profile's own `executable_path`, then `CHROME_PATH`,
  then the browsers installed on `PATH` and in `/Applications`, and last the
  Chromium the meeting notetaker's `install-browser` step downloads into
  Playwright's cache, so a machine with no browser of its own can still run
  tasks once that step has run. `opts` carries the test seams `installed` (the
  `PATH` and `/Applications` candidates) and `downloaded` (options for
  `BrowserInstall.chromium_path/1`).
  """
  @spec resolve(Config.t(), map() | nil, keyword()) ::
          {:ok, executable()} | {:error, Error.t()}
  def resolve(%Config{}, profile, opts \\ []) when is_list(opts) do
    profile
    |> candidates(opts)
    |> Enum.find(fn {path, _label} -> executable?(path) end)
    |> case do
      nil -> {:error, Error.new("chrome_missing", "Chrome executable was not found")}
      {path, label} -> {:ok, %{path: path, label: label}}
    end
  end

  @doc """
  The browser tasks run in: what the configured default profile launches.

  Reads `[fermix_core.browser]` as the launcher does, so a configuration the
  launcher refuses is answered with that refusal rather than with a browser it
  would never start.
  """
  @spec resolve_default() :: {:ok, executable()} | {:error, Error.t()}
  def resolve_default, do: :fermix_core |> Application.get_env(:browser, []) |> resolve_default()

  @spec resolve_default(keyword() | map()) :: {:ok, executable()} | {:error, Error.t()}
  def resolve_default(raw) when is_list(raw) or is_map(raw) do
    with {:ok, config} <- Config.current(raw),
         {:ok, profile, _name} <- Config.profile(config, nil) do
      resolve(config, profile)
    end
  end

  @doc """
  The one sentence for a resolution, shared by the settings row and the Doctor
  row so the two never describe the same machine in different words.
  """
  @spec sentence({:ok, executable()} | {:error, Error.t()}) :: String.t()
  def sentence({:ok, %{label: label}}), do: "Tasks use #{label}."
  def sentence({:error, %Error{code: "chrome_missing"}}), do: @missing_sentence
  def sentence({:error, %Error{message: message}}), do: message

  defp ready_or_cleanup(config, now, requested_port, profile_dir, port_ref, os_pid, runtime) do
    case wait_until_ready(requested_port, profile_dir, port_ref, config, now) do
      {:ok, port, ws_url} ->
        {:ok, runtime |> Map.put(:port, port) |> Map.put(:ws_url, ws_url)}

      {:error, {:exited, status, output}} ->
        kill_process(os_pid, config)
        safe_port_close(port_ref)
        {:error, exited_error(runtime, status, output)}

      {:error, output} ->
        kill_process(os_pid, config)
        safe_port_close(port_ref)
        {:error, not_ready_error(runtime, output)}
    end
  end

  # Exit codes owned by the disclaim shim itself (usage, API unavailable,
  # setdisclaim/attr failures, exec-of-Chrome failure) — everything else is
  # Chrome's own exit.
  @disclaim_exit_codes [64, 70, 71, 72, 74, 75]

  defp exited_error(_runtime, status, output) when status in @disclaim_exit_codes do
    Error.new(
      "disclaim_failed",
      "macOS disclaim shim could not launch Chrome (exit #{status})",
      %{
        "exit_status" => status,
        "chrome_output" => output_tail(output)
      }
    )
  end

  defp exited_error(runtime, status, output) do
    Error.new("cdp_not_ready", "Chrome exited before its CDP endpoint became ready", %{
      "headless" => runtime.headless,
      "port" => runtime.port,
      "exit_status" => status,
      "chrome_output" => output_tail(output)
    })
  end

  # The opaque "did not become ready" is the #1 thing operators hit (e.g. a
  # headless profile that won't start, or a profile dir already in use). Carry
  # the resolved launch mode and Chrome's own stderr tail so the failure is
  # diagnosable instead of a guess.
  defp not_ready_error(runtime, output) do
    Error.new("cdp_not_ready", "Chrome CDP endpoint did not become ready", %{
      "headless" => runtime.headless,
      "port" => runtime.port,
      "chrome_output" => output_tail(output)
    })
  end

  defp output_tail(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.take(-20)
    |> Enum.join("\n")
  end

  @doc """
  Every candidate `resolve/3` tries, in order, as `{path, label}`. Exposed for
  tests.
  """
  @spec candidates(map() | nil, keyword()) :: [{String.t(), String.t()}]
  def candidates(profile, opts \\ []) when is_list(opts) do
    configured =
      for path <- [profile_path(profile), System.get_env("CHROME_PATH")],
          is_binary(path) and path != "",
          do: {path, @configured_label}

    installed = Keyword.get_lazy(opts, :installed, &installed_candidates/0)
    downloaded = downloaded_candidate(Keyword.get(opts, :downloaded, []))

    Enum.uniq_by(configured ++ installed ++ downloaded, fn {path, _label} -> path end)
  end

  defp installed_candidates do
    on_path =
      for {name, label} <- @path_names,
          path = System.find_executable(name),
          is_binary(path),
          do: {path, label}

    on_path ++ @mac_apps
  end

  defp downloaded_candidate(opts) do
    case BrowserInstall.chromium_path(opts) do
      {:ok, path} -> [{path, @downloaded_label}]
      {:error, :not_installed} -> []
    end
  end

  defp profile_path(%{executable_path: path}) when is_binary(path), do: path
  defp profile_path(_profile), do: nil

  defp executable?(path) when is_binary(path), do: File.regular?(path) and File.exists?(path)

  defp headless(%{headless: value}) when value in [true, false], do: {:ok, value}
  defp headless(%{headless: :auto}), do: {:ok, auto_headless?()}

  defp headless(_profile) do
    {:error, Error.new("invalid_config", "Invalid browser headless profile setting")}
  end

  defp auto_headless? do
    case headless_override() do
      {:ok, headless} -> headless
      :none -> linux_without_display?()
    end
  end

  @doc """
  An explicit `FERMIX_BROWSER_HEADLESS` signal, honoured before any host
  default. `HostServer` asks this too, so an automatic pane task's `visible`
  field follows the same override the managed Chrome above follows.
  """
  @spec headless_override() :: {:ok, boolean()} | :none
  def headless_override do
    case System.get_env("FERMIX_BROWSER_HEADLESS") do
      value when value in ["1", "true", "TRUE", "yes"] -> {:ok, true}
      value when value in ["0", "false", "FALSE", "no"] -> {:ok, false}
      _other -> :none
    end
  end

  defp linux_without_display? do
    match?({:unix, :linux}, :os.type()) and is_nil(System.get_env("DISPLAY")) and
      is_nil(System.get_env("WAYLAND_DISPLAY"))
  end

  # An explicit port is honored (and pre-checked); `:auto` defers to Chrome via
  # `--remote-debugging-port=0`, which binds an OS-assigned free port atomically
  # and publishes it in `<user-data-dir>/DevToolsActivePort`. Letting Chrome pick
  # removes the check-then-bind race two concurrent launches had when Fermix
  # scanned a shared range (both could see the same port "free" and collide).
  defp requested_port(%{cdp_port: port}) when is_integer(port) do
    if port_free?(port),
      do: {:ok, port},
      else: {:error, Error.new("port_conflict", "Browser CDP port #{port} is already in use")}
  end

  defp requested_port(%{cdp_port: :auto}), do: {:ok, 0}

  # Drop any DevToolsActivePort a prior (now-dead) Chrome left for this dir, so
  # the readiness wait reads the port the NEW Chrome publishes, never a stale one.
  defp clear_devtools_port(profile_dir) do
    _ = profile_dir |> devtools_port_path() |> File.rm()
    :ok
  end

  defp devtools_port_path(profile_dir), do: Path.join(profile_dir, "DevToolsActivePort")

  defp port_free?(port) do
    case :gen_tcp.listen(port, [:binary, active: false, ip: {127, 0, 0, 1}]) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      {:error, _reason} ->
        false
    end
  end

  # Find a managed Chrome already running for exactly this user-data-dir and
  # return its os pid. Unix-only (release targets are macOS/Linux); on other
  # platforms there is no reuse and we always spawn. The actual CDP port is read
  # from DevToolsActivePort, not parsed from ps — with `--remote-debugging-port=0`
  # the ps args show "0", not the OS-assigned port.
  defp running_pid_for_dir(profile_dir) do
    if unix?(), do: parse_ps_pid(ps_output(), profile_dir), else: :none
  end

  defp ps_output do
    case System.cmd("ps", ["-axww", "-o", "pid=,command="], stderr_to_stdout: true) do
      {output, 0} -> output
      _other -> ""
    end
  rescue
    _error -> ""
  end

  @doc """
  Parse `ps -o pid=,command=` output for a managed Chrome bound to exactly
  `profile_dir`, returning `{:ok, os_pid}` or `:none`. Exposed for tests.
  """
  @spec parse_ps_pid(String.t(), String.t()) :: {:ok, pos_integer()} | :none
  def parse_ps_pid(output, profile_dir) when is_binary(output) and is_binary(profile_dir) do
    output |> String.split("\n") |> Enum.find_value(:none, &parse_chrome_pid(&1, profile_dir))
  end

  # Exact-token match on --user-data-dir avoids a prefix collision between
  # e.g. ".../fermix" and ".../fermix_visible".
  defp parse_chrome_pid(line, profile_dir) do
    tokens = String.split(line)

    with true <- ("--user-data-dir=" <> profile_dir) in tokens,
         pid when is_integer(pid) <- parse_int(List.first(tokens)) do
      {:ok, pid}
    else
      _other -> nil
    end
  end

  defp parse_int(nil), do: nil

  defp parse_int(value) do
    case Integer.parse(value) do
      {int, _rest} -> int
      :error -> nil
    end
  end

  # Profile locking is left to Chrome itself: a stale SingletonLock (owner dead)
  # is cleaned up by Chrome on startup, and a genuinely live lock makes Chrome
  # refuse to start, which surfaces here as a `cdp_not_ready` error after
  # `ready_or_cleanup/5` reaps the failed launch. We deliberately do NOT parse
  # the lock and kill the owning PID — a recycled PID could belong to an
  # unrelated process, and a false "locked" verdict has no safe recovery.
  defp launch(executable, profile_dir, port, headless) do
    args = launch_args(profile_dir, port, headless)

    with {:ok, {spawn_target, spawn_args}} <-
           spawn_plan(executable, args, :os.type(), disclaim_shim_path()) do
      port_ref =
        Port.open({:spawn_executable, spawn_target}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          {:args, spawn_args}
        ])

      {:os_pid, os_pid} = Port.info(port_ref, :os_pid)
      {:ok, port_ref, os_pid}
    end
  rescue
    error -> {:error, Error.new("launch_failed", Exception.message(error))}
  end

  # The score every Chrome process starts with on Linux: the highest, so out of
  # memory the kernel stops Chrome before the engine, which runs every channel
  # (M75's memory guard). A constant until a measurement on the smallest server
  # Always On creates sets it.
  @linux_oom_score_adj 1000
  @linux_oom_guard "echo #{@linux_oom_score_adj} >/proc/self/oom_score_adj && exec \"$@\""

  @doc """
  Compute the spawn target and argv for launching Chrome.

  On macOS Chrome is spawned through the `disclaim` exec shim (`fermix_nif`
  priv) so it becomes its own TCC responsible process. Spawned directly, its
  bundle-probing is attributed to the fermix daemon and raises an App
  Management prompt keyed to the versioned install path — a new one every
  release. The shim SETEXECs Chrome in place, so the pid the Port observes IS
  Chrome's. A missing shim refuses loud: an undisclaimed fallback spawn would
  silently resurrect the prompt churn.

  On Linux Chrome is spawned through `/bin/sh`, which raises its own
  `oom_score_adj` to the highest score and then execs Chrome in place, so the
  pid is again Chrome's and every process Chrome starts inherits the score.
  Any process may raise its own score; one the shell cannot write stops the
  launch, and its sentence reaches the launch error. Exposed for tests.
  """
  @spec spawn_plan(String.t(), [String.t()], {atom(), atom()}, String.t() | nil) ::
          {:ok, {String.t(), [String.t()]}} | {:error, Error.t()}
  def spawn_plan(_executable, _args, {:unix, :darwin}, nil) do
    {:error,
     Error.new(
       "shim_missing",
       "macOS disclaim shim is not built — rebuild fermix (mix compile) or reinstall"
     )}
  end

  def spawn_plan(executable, args, {:unix, :darwin}, shim) when is_binary(shim) do
    {:ok, {shim, [executable | args]}}
  end

  def spawn_plan(executable, args, {:unix, :linux}, _shim) do
    {:ok, {"/bin/sh", ["-c", @linux_oom_guard, "sh", executable | args]}}
  end

  def spawn_plan(executable, args, _os_type, _shim), do: {:ok, {executable, args}}

  defp disclaim_shim_path do
    path = Application.app_dir(:fermix_nif, "priv/disclaim")
    if File.regular?(path), do: path, else: nil
  end

  @doc """
  The argv a managed Chrome is launched with. Exposed for tests.
  """
  @spec launch_args(String.t(), non_neg_integer(), boolean()) :: [String.t()]
  def launch_args(profile_dir, port, headless)
      when is_binary(profile_dir) and is_integer(port) and is_boolean(headless) do
    [
      "--remote-debugging-port=#{port}",
      "--user-data-dir=#{profile_dir}",
      "--no-first-run",
      "--no-default-browser-check",
      "--disable-background-timer-throttling",
      "--disable-default-apps",
      "--disable-features=Translate,MediaRouter",
      # A site that registers its WebMCP tools only when the native API exists
      # is invisible to the `webmcp` action without this. Separate list from the
      # disabled features above; Chrome ignores a feature name it does not know,
      # so a rename degrades to `webmcp_unavailable` and breaks nothing else.
      "--enable-features=WebMCP",
      # `--remote-debugging-port=0`, the port an `:auto` profile asks for, makes
      # Chrome report `navigator.webdriver` true to every page (a real port
      # number does not), and Google sign-in refuses a browser that reports it
      # ("This browser or app may not be secure"), as bot walls do. This turns
      # the report off and keeps the port Chrome picks. Chrome shows its
      # "unsupported command-line flag" bar under the toolbar for it.
      "--disable-blink-features=AutomationControlled",
      # Teardown SIGKILLs Chrome, so every relaunch would otherwise open with a
      # "Restore pages?" bubble the agent then has to see past (or click away).
      "--hide-crash-restore-bubble",
      "--password-store=basic",
      # A fresh profile's first launch on macOS otherwise raises the blocking
      # "Chrome wants to use your keychain" OS prompt mid-run (harmless flag
      # elsewhere; Playwright ships it unconditionally too).
      "--use-mock-keychain",
      "about:blank"
    ]
    |> maybe_headless(headless)
    |> maybe_linux_arg()
  end

  defp maybe_headless(args, true), do: ["--headless=new" | args]
  defp maybe_headless(args, false), do: args

  defp maybe_linux_arg(args) do
    if match?({:unix, :linux}, :os.type()), do: ["--disable-dev-shm-usage" | args], else: args
  end

  defp wait_until_ready(requested_port, profile_dir, port_ref, %Config{} = config, now) do
    deadline = now.() + config.launch_timeout_ms
    expired? = fn -> now.() >= deadline end
    do_wait_until_ready(requested_port, profile_dir, port_ref, expired?, config, "")
  end

  # Two-stage readiness sharing one deadline: learn the actual port (Chrome
  # publishes DevToolsActivePort once its CDP server binds), then confirm the
  # endpoint answers `/json/version`.
  defp do_wait_until_ready(requested_port, profile_dir, port_ref, expired?, config, output) do
    output = output <> drain_port(port_ref)

    with :running <- early_exit_status(port_ref),
         {:ok, port} <- resolve_port(requested_port, profile_dir),
         {:ok, ws_url} <- fetch_version(port, config) do
      {:ok, port, ws_url}
    else
      {:exited, status} ->
        {:error, {:exited, status, output <> drain_port(port_ref)}}

      _not_ready ->
        if expired?.() do
          {:error, output <> drain_port(port_ref)}
        else
          Process.sleep(config.cdp_ready_poll_interval_ms)
          do_wait_until_ready(requested_port, profile_dir, port_ref, expired?, config, output)
        end
    end
  end

  # On macOS the spawn target is the disclaim shim: any pre-ready exit is
  # terminal (a shim refusal, or Chrome dying/forwarding to an existing
  # instance), so fail fast with the exit code instead of burning the launch
  # timeout. Other platforms keep today's behavior untouched — a forking
  # wrapper script may legitimately exit while Chrome lives on.
  defp early_exit_status(port_ref) do
    if darwin?() do
      receive do
        {^port_ref, {:exit_status, status}} -> {:exited, status}
      after
        0 -> :running
      end
    else
      :running
    end
  end

  defp resolve_port(0, profile_dir), do: read_devtools_port(profile_dir)
  defp resolve_port(port, _profile_dir) when port > 0, do: {:ok, port}

  @doc """
  Read the CDP port Chrome bound from `<user-data-dir>/DevToolsActivePort`
  (line 1 is the port). Chrome writes it for any `--remote-debugging-port`,
  including `0`, once the endpoint is listening. Exposed for tests.
  """
  @spec read_devtools_port(String.t()) :: {:ok, pos_integer()} | {:error, term()}
  def read_devtools_port(profile_dir) do
    with {:ok, contents} <- File.read(devtools_port_path(profile_dir)),
         [line | _rest] <- String.split(contents, "\n"),
         {port, _rest} <- Integer.parse(String.trim(line)) do
      {:ok, port}
    else
      _other -> {:error, :no_devtools_port}
    end
  end

  # Non-blocking drain of whatever Chrome has written to the (stderr-merged)
  # port so far. Runs in the ProfileServer process that owns the port; only
  # matches port-data frames, leaving other messages in the mailbox.
  defp drain_port(port_ref) do
    receive do
      {^port_ref, {:data, data}} -> data <> drain_port(port_ref)
    after
      0 -> ""
    end
  end

  defp fetch_version(port, %Config{} = config) do
    url = "http://127.0.0.1:#{port}/json/version"

    # Loopback, so always a direct route; routed all the same, so no HTTP site
    # in the daemon decides its own way out.
    request =
      Req.new(
        method: :get,
        url: url,
        receive_timeout: config.cdp_version_probe_timeout_ms,
        retry: false
      )
      |> Egress.attach(:direct)

    case Req.request(request) do
      {:ok, %{status: 200, body: %{"webSocketDebuggerUrl" => ws_url}}} -> {:ok, ws_url}
      {:ok, %{status: 200, body: body}} when is_binary(body) -> decode_version(body)
      other -> {:error, other}
    end
  end

  defp decode_version(body) do
    case Jason.decode(body) do
      {:ok, %{"webSocketDebuggerUrl" => ws_url}} -> {:ok, ws_url}
      other -> {:error, other}
    end
  end

  # Guaranteed teardown: SIGTERM, wait the grace, then SIGKILL. Unix-only;
  # release targets are macOS/Linux. Non-unix falls back to closing the port.
  defp kill_process(os_pid, %Config{} = config) when is_integer(os_pid) do
    if unix?() do
      signal(os_pid, "TERM")

      unless wait_exit(os_pid, config.stop_grace_ms) do
        signal(os_pid, "KILL")
        wait_exit(os_pid, config.kill_grace_ms)
      end
    end

    :ok
  end

  defp kill_process(_os_pid, %Config{}), do: :ok

  defp signal(os_pid, name) do
    _ = System.cmd("kill", ["-#{name}", Integer.to_string(os_pid)], stderr_to_stdout: true)
    :ok
  rescue
    _error -> :ok
  end

  defp wait_exit(os_pid, grace_ms) do
    Process.sleep(grace_ms)
    not os_pid_alive?(os_pid)
  end

  defp os_pid_alive?(os_pid) when is_integer(os_pid) do
    unix?() and
      match?(
        {_output, 0},
        System.cmd("kill", ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true)
      )
  rescue
    _error -> false
  end

  defp safe_port_close(port_ref) when is_port(port_ref) do
    Port.close(port_ref)
    :ok
  rescue
    _error -> :ok
  end

  defp safe_port_close(_port_ref), do: :ok

  defp unix?, do: match?({:unix, _}, :os.type())

  defp darwin?, do: match?({:unix, :darwin}, :os.type())
end
