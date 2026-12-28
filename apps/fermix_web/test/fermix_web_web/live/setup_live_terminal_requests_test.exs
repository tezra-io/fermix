defmodule FermixWebWeb.SetupLiveTerminalRequestsTest do
  # The switch under the setup page's coding pane for the requests of a Claude
  # Code session in a terminal, drawn from the `harness_machine` settings section
  # and saved through it. Every case runs in a temporary FERMIX_HOME against the
  # stub keychain and a stand-in `claude`, with the environment of the three
  # applications put back afterwards.
  use FermixWebWeb.ConnCase

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias FermixCore.Coding.Executor.ClaudeTerminalPlugin
  alias FermixCore.Coding.Executor.ClaudeTerminalSupervisor
  alias FermixCore.Coding.Executor.ClaudeTerminalSwitch
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Harness.Config
  alias FermixCore.Home.Archive.ConfigText
  alias FermixCore.Setup.MachineFile
  alias FermixCore.Setup.RestartState
  alias FermixTestSupport.ClaudePluginCli
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.SecretWriterStub

  @apps [:fermix_core, :fermix_channels, :fermix_web]
  @host [macos?: true, computer?: false]
  @off %{on?: false, state: :off, failed: nil}
  @label "Show Claude Code's terminal requests in Fermix"
  @switch "#terminal-requests-switch"
  @card "#terminal-requests"
  @said "#terminal-requests-said"
  @refusal "#terminal-requests-refusal"
  # The bound on what one save takes, on a busy runner.
  @saved_ms 30_000

  setup %{conn: conn} do
    envs = for app <- @apps, do: {app, Application.get_all_env(app)}
    previous = System.get_env("FERMIX_HOME")
    # Short enough for a socket's path.
    home = Path.join(System.tmp_dir!(), "wt-#{System.unique_integer([:positive, :monotonic])}")
    SafeRm.mark!(home)
    File.mkdir_p!(home)
    System.put_env("FERMIX_HOME", home)
    SecretWriterStub.reset()
    Application.put_env(:fermix_core, :secret_writer, SecretWriterStub)
    Application.put_env(:fermix_core, :harness, [])
    Application.put_env(:fermix_web, :harness_detector, fn -> %{"claude" => detected()} end)
    :ok = RestartState.record_persisted_baseline()

    on_exit(fn ->
      Enum.each(envs, &restore_env/1)
      SecretWriterStub.reset()

      if previous,
        do: System.put_env("FERMIX_HOME", previous),
        else: System.delete_env("FERMIX_HOME")

      SafeRm.rm_rf!(home)
      :ok = RestartState.record_persisted_baseline()
    end)

    %{conn: authorize_setup(conn), home: home}
  end

  test "the coding pane shows the switch, off, and what it does", %{conn: conn} do
    view = page(conn, [terminal_requests: @off] ++ @host)
    assert has_element?(view, @card, @label)
    assert has_element?(view, @switch <> " button", "Off")
    assert has_element?(view, @card, "your Fermix apps show the request too")
    assert has_element?(view, @card, "Codex in a terminal is not covered.")
    refute has_element?(view, @said)
  end

  test "and why it went off by itself", %{conn: conn} do
    gone = %{@off | state: {:off, {:gone, :disabled}}}
    view = page(conn, [terminal_requests: gone] ++ @host)
    assert has_element?(view, @switch <> " button", "Off")
    assert has_element?(view, @said, "the plugin was turned off in Claude Code")
  end

  # The switch is the home's: a linked computer's page has no such section.
  test "a linked computer's page has none", %{conn: conn} do
    view = page(conn, terminal_requests: @off, macos?: true, computer?: true)
    assert has_element?(view, "#coding-form")
    refute has_element?(view, @card)
  end

  test "and takes no press of one that it did not show", %{conn: conn} do
    test = self()

    switch = fn turn, _ms ->
      send(test, {:turned, turn})
      @off
    end

    linked = [macos?: true, computer?: true, terminal_requests_switch: switch]
    view = page(conn, linked)
    render_submit(view, "terminal_requests_switch", %{"enabled" => "true"})
    render_async(view, @saved_ms)
    assert has_element?(view, "#coding-form")
    refute has_element?(view, @card)
    refute_received {:turned, _turn}
  end

  # A page waits for all of a change. Where the switch did not say what came of it,
  # and then says that it is off, only the refusal tells.
  test "a press that is not answered says so", %{conn: conn} do
    test = self()

    switch = fn turn, ms ->
      send(test, {:turned, turn, ms})
      {:error, :no_answer}
    end

    view = page(conn, [terminal_requests: @off, terminal_requests_switch: switch] ++ @host)
    refute has_element?(view, @refusal)
    view |> element(@switch) |> render_submit()
    render_async(view, @saved_ms)
    assert_received {:turned, :turn_on, ms}
    assert ms == ClaudeTerminalSwitch.turn_ms()
    assert has_element?(view, @refusal, "Fermix could not check this just now.")
    assert has_element?(view, @switch <> " button:not([disabled])", "Off")
    refute has_element?(view, @said)
  end

  describe "a press" do
    setup :claude

    test "turns it on beside the page, which says so until it is done", %{conn: conn} = ctx do
      start(ctx, held(ctx))
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      view = page(conn, @host)
      view |> element(@switch) |> render_submit()
      assert_receive {:asks, installing}, @saved_ms
      assert has_element?(view, @switch <> " button[disabled]", "Turning on")

      # The page still answers, and a press it did not offer changes nothing.
      render_click(view, "select_tab", %{"tab" => "voice"})
      render_submit(view, "terminal_requests_switch", %{"enabled" => "false"})
      open(view)
      assert has_element?(view, @said, "Fermix is turning this on.")

      send(installing, :go_on)
      render_async(view, @saved_ms)
      assert has_element?(view, @switch <> " button:not([disabled])", "On")
      refute has_element?(view, @said)
      assert stored(ctx) == {:ok, "true"}

      # The page's other save, from what it read since, leaves the switch alone.
      view
      |> form("form[phx-submit=\"save_coding\"]", coding_form: %{harness_approved: "true"})
      |> render_submit()

      assert Config.approved?()
      assert stored(ctx) == {:ok, "true"}

      view |> element(@switch) |> render_submit()
      assert_receive {:asks, removing}, @saved_ms
      assert has_element?(view, @switch <> " button[disabled]", "Turning off")
      send(removing, :go_on)
      render_async(view, @saved_ms)
      assert has_element?(view, @switch <> " button", "Off")
      assert stored(ctx) == {:ok, "false"}
    end

    test "that is refused says why, once", %{conn: conn} = ctx do
      File.rename!(ctx.claude, ctx.claude <> "-away")
      start(ctx)
      view = page(conn, @host)

      log =
        capture_log(fn ->
          view |> element(@switch) |> render_submit()
          send(self(), {:drawn, render_async(view, @saved_ms)})
        end)

      assert_receive {:drawn, html}
      assert log =~ ":cli_unavailable"
      assert has_element?(view, @switch <> " button", "Off")
      assert length(String.split(html, "Claude Code is not installed on this Mac")) == 2
      refute has_element?(view, @refusal)
    end

    # The row then says what runs, and not that this press changed nothing.
    test "while another change runs says that Fermix is busy", %{conn: conn} = ctx do
      start(ctx, held(ctx))
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      view = page(conn, @host)
      turning = Task.async(&ClaudeTerminalSwitch.turn_on/0)
      assert_receive {:asks, installing}, @saved_ms
      assert has_element?(view, @switch <> " button", "Off")
      view |> element(@switch) |> render_submit()
      render_async(view, @saved_ms)
      assert has_element?(view, @refusal, "Fermix is still working on the last change here.")
      assert has_element?(view, @said, "Fermix is turning this on.")
      send(installing, :go_on)
      assert Task.await(turning, @saved_ms) == :ok
      open(view)
      assert has_element?(view, @switch <> " button", "On")
    end

    # The row asks for a reload of the settings, which the page's banner has.
    test "over an edit made outside Fermix is let through by a reload", %{conn: conn} = ctx do
      machine = MachineFile.path(ctx.home)
      File.write!(machine, "[fermix_core.harness]\napproved = false\n")
      :ok = RestartState.record_persisted_baseline()
      start(ctx)
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      view = page(conn, @host)
      reload = ~s|button[phx-click="reload_settings"]|
      refute has_element?(view, reload)
      File.write!(machine, "[fermix_core.harness]\napproved = true\n")

      log =
        capture_log(fn ->
          view |> element(@switch) |> render_submit()
          render_async(view, @saved_ms)
        end)

      assert log =~ "external_change"
      assert stored(ctx) == :absent
      assert has_element?(view, @said, "The settings file changed outside Fermix.")
      refute has_element?(view, @refusal)
      view |> element(reload) |> render_click()
      refute has_element?(view, reload)
      view |> element(@switch) |> render_submit()
      render_async(view, @saved_ms)
      assert has_element?(view, @switch <> " button", "On")
      assert stored(ctx) == {:ok, "true"}
    end
  end

  defp page(conn, settings) do
    Application.put_env(:fermix_web, :terminal_requests, settings)
    {:ok, view, _html} = live(conn, "/setup?tab=channels")
    open(view)
    view
  end

  defp open(view), do: view |> element("button[phx-value-tab=\"coding\"]") |> render_click()

  defp claude(ctx) do
    user = SafeRm.make_tmp_dir!("setup-live-terminal-requests")
    on_exit(fn -> SafeRm.rm_rf!(user) end)
    claude = ClaudePluginCli.install!(user)
    ClaudePluginCli.answers(user, "list", 0, [])
    curl = Path.join(user, "curl")
    File.write!(curl, "#!/bin/sh\necho 'Features: UnixSockets'\n")
    File.chmod!(curl, 0o700)

    opts = [
      profile: "general",
      fermix_home: ctx.home,
      find_executable: fn "claude" -> if File.exists?(claude), do: claude end,
      curl: curl,
      worker: start_supervised!({WorkerManager, name: nil}),
      home: user,
      user: "owner",
      path: "/bin:/usr/bin",
      claude_config_dir: Path.join(user, "claude-state")
    ]

    %{user: user, claude: claude, opts: opts}
  end

  defp start(ctx, opts \\ []),
    do: start_supervised!({ClaudeTerminalSupervisor, Keyword.merge(ctx.opts, opts)})

  # A `claude` each change has once the test says so.
  defp held(ctx) do
    test = self()

    find = fn "claude" ->
      unless Process.get(:let_go) do
        send(test, {:asks, self()})

        receive do
          :go_on -> Process.put(:let_go, true)
        end
      end

      ctx.claude
    end

    [find_executable: find]
  end

  defp ours(ctx) do
    plugin = [fermix_home: ctx.home, profile: "general"]

    ClaudePluginCli.row(%{
      version: ClaudeTerminalPlugin.version(plugin),
      readFromFolder: Path.join(ClaudeTerminalPlugin.dir(plugin), "plugin")
    })
  end

  defp detected do
    %{
      vendor: "claude",
      binary: "/invented/claude",
      available?: true,
      version: "claude 9.9.9",
      auth: :authenticated
    }
  end

  defp stored(ctx) do
    machine = File.read!(MachineFile.path(ctx.home))
    ConfigText.value(machine, "fermix_core.harness", "claude_terminal_requests")
  end

  defp restore_env({app, entries}) do
    for {key, _value} <- Application.get_all_env(app),
        not Keyword.has_key?(entries, key),
        do: Application.delete_env(app, key)

    for {key, value} <- entries, do: Application.put_env(app, key, value)
  end
end
