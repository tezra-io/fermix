defmodule FermixCore.Coding.ClaudeTerminalSwitchTest do
  @moduledoc """
  Terminal requests for Claude Code on this computer: turned on and off, what an
  engine start makes of what is stored, and what a failure leaves. A stand-in
  `claude` answers, and the switch's deadline is the test's to deliver.
  """
  # async: false: the settings' home is an environment variable, the approval beside
  # what is stored is in application environment, and the switch has one name.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias FermixCore.Coding.Executor
  alias FermixCore.Coding.Executor.ClaudeTerminalPlugin
  alias FermixCore.Coding.Executor.ClaudeTerminalSupervisor
  alias FermixCore.Coding.Executor.ClaudeTerminalSwitch
  alias FermixCore.Coding.Executor.TerminalDoor
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Harness.Config
  alias FermixCore.Home.Archive.ConfigText
  alias FermixCore.Setup.ConfigStore
  alias FermixCore.Setup.MachineFile
  alias FermixCore.Setup.RestartState
  alias FermixCore.SocketPath
  alias FermixTestSupport.ClaudePluginCli
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.SecretWriterStub
  alias FermixTestSupport.TelemetryCapture
  alias FermixTestSupport.TerminalSource
  alias FermixTestSupport.WatchedProcess

  @table "fermix_core.harness"
  @key "claude_terminal_requests"
  @look "plugin list --json"
  @remove "plugin marketplace remove fermix-approvals --json"
  @installs [
    "plugin install fermix-approvals@fermix-approvals --scope user --json",
    "plugin update fermix-approvals@fermix-approvals --scope user --json"
  ]
  # The bound on one exchange, with the door or of one command, on a busy runner.
  @answer_ms 10_000
  # The bound on a whole turn or look, and on what comes after some of one: its
  # steps run one after another, at the most six commands and `curl`.
  @work_ms 7 * @answer_ms
  # A test takes several turns, and is not ended while one of them may still run.
  @moduletag timeout: 5 * @work_ms
  # The most one command of Claude Code's takes: 30 s, 2 s for what it still says
  # and 10 s to end one that hangs (`Executor.Native`).
  @command_ms 42_000
  # What is beside them, each at its most: the settings asked twice and written
  # twice (50 s), `curl` (10 s), and the door opened, asked and shut (20 s).
  @rest_ms 80_000
  # How long after one look the next may run that a read lets run.
  @between_looks_ms 10_000

  setup {FermixTestSupport.AppSettings, :restore_on_exit}

  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  # A Fermix home as short as it can be: the socket's whole path has 103 bytes.
  setup %{worker: worker} do
    before =
      for key <- [:harness, :secret_writer], do: {key, Application.fetch_env(:fermix_core, key)}

    previous_home = System.get_env("FERMIX_HOME")
    home = Path.join(System.tmp_dir!(), "ts-#{System.unique_integer([:positive, :monotonic])}")
    SafeRm.mark!(home)
    user = SafeRm.make_tmp_dir!("claude-terminal-switch")
    File.mkdir_p!(home)
    System.put_env("FERMIX_HOME", home)
    SecretWriterStub.reset()
    Application.put_env(:fermix_core, :secret_writer, SecretWriterStub)
    Application.put_env(:fermix_core, :harness, approved: true)

    on_exit(fn ->
      Enum.each(before, &restore/1)
      SecretWriterStub.reset()

      if previous_home,
        do: System.put_env("FERMIX_HOME", previous_home),
        else: System.delete_env("FERMIX_HOME")

      Enum.each([home, user], &SafeRm.rm_rf!/1)
    end)

    claude = ClaudePluginCli.install!(user)
    curl = Path.join(user, "curl")
    File.write!(curl, "#!/bin/sh\necho 'Features: UnixSockets'\n")
    File.chmod!(curl, 0o700)
    test = self()

    opts = [
      profile: "general",
      find_executable: fn "claude" -> if File.exists?(claude), do: claude end,
      curl: curl,
      worker: worker,
      home: user,
      user: "owner",
      path: "/bin:/usr/bin",
      claude_config_dir: Path.join(user, "claude-state"),
      schedule: fn message, ms -> send(test, {:scheduled, message, ms}) end
    ]

    %{
      home: home,
      user: user,
      claude: claude,
      curl: curl,
      opts: opts,
      socket: TerminalDoor.socket_path(home),
      plugin: [fermix_home: home, profile: "general"]
    }
  end

  defp restore({key, {:ok, value}}), do: Application.put_env(:fermix_core, key, value)
  defp restore({key, :error}), do: Application.delete_env(:fermix_core, key)

  defp start(ctx, opts \\ []),
    do: start_supervised!({ClaudeTerminalSupervisor, Keyword.merge(ctx.opts, opts)})

  # What a computer whose switch is on has stored.
  defp store_on(ctx), do: store(ctx, true)

  defp store(ctx, on?) do
    pairs = [{"approved", "true"}, {@key, to_string(on?)}]
    :ok = ConfigStore.put_machine_table(ctx.home, @table, pairs)
  end

  defp stored(ctx) do
    machine = MachineFile.path(ctx.home)

    if File.exists?(machine),
      do: ConfigText.value(File.read!(machine), @table, @key),
      else: :absent
  end

  defp off_and_shut?(ctx, standing \\ :off) do
    ClaudeTerminalSwitch.state() == standing and stored(ctx) != {:ok, "true"} and
      not File.exists?(ctx.socket)
  end

  defp calls(ctx), do: ClaudePluginCli.calls(ctx.user)
  defp add(ctx), do: "plugin marketplace add #{ClaudeTerminalPlugin.dir(ctx.plugin)} --json"

  # The plugin of this home as Claude Code lists it, at the version written now.
  defp ours(ctx, changed \\ %{}) do
    %{
      version: ClaudeTerminalPlugin.version(ctx.plugin),
      readFromFolder: Path.join(ClaudeTerminalPlugin.dir(ctx.plugin), "plugin")
    }
    |> Map.merge(changed)
    |> ClaudePluginCli.row()
  end

  defp lists(ctx, rows), do: ClaudePluginCli.answers(ctx.user, "list", 0, rows)

  defp elsewhere(ctx),
    do: ours(ctx, %{readFromFolder: Path.join([ctx.user, "another-home", "plugin"])})

  defp turned_on(ctx) do
    start(ctx)
    lists(ctx, [])
    ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
    assert :ok = ClaudeTerminalSwitch.turn_on()
  end

  # A `claude` the test lets the switch have: `:go` this once, `:go_on` for all the
  # rest of what it does. Until then that stands still, with its door open.
  defp held(ctx) do
    test = self()

    find = fn "claude" ->
      unless Process.get(:let_go) do
        send(test, {:asks, self()})

        receive do
          :go -> :ok
          :go_on -> Process.put(:let_go, true)
        end
      end

      if File.exists?(ctx.claude), do: ctx.claude
    end

    [find_executable: find]
  end

  # Up to three commands come before it asks again.
  defp asks do
    assert_receive {:asks, task}, @work_ms
    task
  end

  # A `refresh` that waits for what runs, and so starts no look of its own.
  defp joining do
    switch = Process.whereis(ClaudeTerminalSwitch)

    overheard(switch, fn ->
      refresh = Task.async(&ClaudeTerminalSwitch.refresh/0)
      assert_receive {:trace, ^switch, :receive, {:"$gen_call", _from, :look}}
      refresh
    end)
  end

  # A turn that is asked for while something runs, once the switch heard of it.
  defp queued(turn) do
    switch = Process.whereis(ClaudeTerminalSwitch)

    overheard(switch, fn ->
      turning = Task.async(ClaudeTerminalSwitch, turn, [])
      assert_receive {:trace, ^switch, :receive, {:"$gen_call", _from, ^turn}}
      turning
    end)
  end

  # How an engine's start finds it, by the one look it takes.
  defp started(ctx, opts \\ []) do
    start(ctx, held(ctx) ++ opts)
    looking = asks()
    refresh = joining()
    send(looking, :go_on)
    Task.await(refresh, @work_ms)
  end

  # What a script's request is answered with.
  defp asked(ctx) do
    {:ok, socket} =
      :gen_tcp.connect({:local, ctx.socket}, 0, [:binary, active: false], @answer_ms)

    head = "POST /permission-request HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n"
    kind = "content-type: application/json\r\ncontent-length: 2\r\n\r\n{}"
    :ok = :gen_tcp.send(socket, head <> kind)
    socket |> read("") |> String.split("\r\n\r\n") |> List.last()
  end

  defp read(socket, read) do
    case :gen_tcp.recv(socket, 0, @answer_ms) do
      {:ok, more} -> read(socket, read <> more)
      {:error, :closed} -> read
    end
  end

  defp door do
    [{_, door, _, _}] = DynamicSupervisor.which_children(ClaudeTerminalSwitch.Doors)
    door
  end

  # Ends the door as nothing asks it to, once nothing listens for it any more.
  defp kill_door do
    door = door()
    listener = WatchedProcess.monitor!(:sys.get_state(door).listener)
    Process.exit(door, :kill)
    assert_receive {:DOWN, ^listener, :process, _, _}
  end

  # Ends the door while the switch only watches it, and answers once it heard.
  defp switch_loses_door do
    switch = Process.whereis(ClaudeTerminalSwitch)
    door = door()

    overheard(switch, fn ->
      kill_door()
      assert_receive {:trace, ^switch, :receive, {:DOWN, _, :process, ^door, :killed}}
    end)
  end

  # A folder that is a file: no door can be made in it.
  defp no_room_for_a_door(ctx) do
    device = Path.join(ctx.home, "device")
    if File.exists?(device), do: File.rename!(device, device <> "-away")
    File.write!(device, "")
  end

  # The deadline of what runs now, which the switch has answered from: those of
  # what is over came before it.
  defp overdue(last \\ nil) do
    receive do
      {:scheduled, {:overdue, _} = overdue, _ms} -> overdue(overdue)
    after
      0 -> last
    end
  end

  # The engine's own process of the settings, which other tests use: it goes on
  # however the test ends.
  defp suspend_settings do
    settings = Process.whereis(RestartState)
    on_exit(fn -> :sys.resume(settings) end)
    :ok = :sys.suspend(settings)
    settings
  end

  defp room_for_a_door(ctx) do
    device = Path.join(ctx.home, "device")
    File.rename!(device, device <> "-file")
    File.rename!(device <> "-away", device)
  end

  # Runs `fun` while the test is told of all that `process` hears: what it heard
  # is dealt with before it answers the test's next call.
  defp overheard(process, fun) do
    1 = :erlang.trace(process, true, [:receive])
    answer = fun.()
    1 = :erlang.trace(process, false, [:receive])
    answer
  end

  # Ends the call that `server` was asked `request` by, as its time running out
  # does: the caller gives up, and what it asked stays with the server. What a turn
  # does before it asks comes first. The message's shape is `GenServer.call/3`'s
  # own: to do without it the test would wait those 5 s each time.
  defp gives_up(server, request) do
    assert_receive {:trace, ^server, :receive,
                    {:"$gen_call", {caller, [:alias | ref]}, ^request}},
                   @work_ms

    send(caller, {:DOWN, ref, :process, server, :timeout})
  end

  # What `settings_of/1` finds changed outside Fermix, once it runs.
  defp change_outside(ctx) do
    machine = MachineFile.path(ctx.home)

    File.write!(
      machine,
      File.read!(machine) <> "\n[fermix_core.computer_use]\nbackground = true\n"
    )
  end

  # The machine file as edits by hand can leave it, which can be read and says
  # nothing: a stamp that is no number, and a key where a table is, which a table
  # follows or none does.
  defp undecodable(text) do
    stamped = String.replace(text, ~r/^generation = \d+$/m, ~s(generation = "five"))
    assert stamped != text
    [stamped, "fermix_core = 5\n" <> text, "fermix_core = 5\n"]
  end

  # A process of this home's settings, for the switch to ask.
  defp settings_of(ctx) do
    server = :"switch_settings_#{System.unique_integer([:positive])}"
    machine = MachineFile.path(ctx.home)
    unless File.exists?(machine), do: File.write!(machine, "[#{@table}]\napproved = false\n")
    start_supervised!({RestartState, name: server})
    server
  end

  describe "turning them on" do
    test "a computer that never did has no door, and Claude Code is asked nothing", ctx do
      start(ctx)
      assert ClaudeTerminalSwitch.state() == :off
      assert ClaudeTerminalSwitch.refresh() == :off
      assert off_and_shut?(ctx)
      assert calls(ctx) == []
    end

    test "nor where the settings cannot be read for a while, which is said", ctx do
      :ok = ConfigStore.put_machine_table(ctx.home, @table, [{"approved", "true"}])
      machine = MachineFile.path(ctx.home)
      text = File.read!(machine)
      start(ctx)
      switch = Process.whereis(ClaudeTerminalSwitch)

      for bad <- undecodable(text) do
        File.write!(machine, bad)
        looked = ClaudeTerminalSwitch.refresh()
        assert {:not_working, {:not_read, {:config, ^machine, words}} = reason} = looked
        assert is_binary(words)
        assert ClaudeTerminalSwitch.state() == looked
        assert ClaudeTerminalSwitch.turn_on() == {:error, reason}
        File.write!(machine, text)
        assert ClaudeTerminalSwitch.refresh() == :off
      end

      assert Process.whereis(ClaudeTerminalSwitch) == switch
      # Nor by an engine that starts then.
      :ok = stop_supervised(ClaudeTerminalSupervisor)
      File.chmod!(machine, 0o000)
      start(ctx)
      looked = ClaudeTerminalSwitch.state()
      File.chmod!(machine, 0o600)
      assert looked == {:not_working, {:not_read, {:config, machine, :eacces}}}
      assert ClaudeTerminalSwitch.refresh() == :off
      assert off_and_shut?(ctx)
      assert calls(ctx) == []
    end

    test "opens the door, installs the plugin, looks at it, and only then is stored", ctx do
      :ok = ConfigStore.put_machine_table(ctx.home, @table, [{"approved", "true"}])
      turned_on(ctx)
      assert ClaudeTerminalSwitch.state() == :on
      assert asked(ctx) == "{}"
      assert calls(ctx) == [add(ctx)] ++ @installs ++ [@look]
      assert stored(ctx) == {:ok, "true"}
      # The approval beside it is what it was.
      machine = File.read!(MachineFile.path(ctx.home))
      assert ConfigText.value(machine, @table, "approved") == {:ok, "true"}
      assert Config.approved?()
    end

    test "is on in the next engine too", ctx do
      turned_on(ctx)
      :ok = stop_supervised(ClaudeTerminalSupervisor)
      refute File.exists?(ctx.socket)
      # A file that had no table for it has the approval too, as every one that has,
      # and as this engine has it.
      machine = File.read!(MachineFile.path(ctx.home))
      assert ConfigText.value(machine, @table, "approved") == {:ok, "true"}
      start(ctx)
      assert ClaudeTerminalSwitch.refresh() == :on
      assert asked(ctx) == "{}"
    end

    test "is refused by a home whose settings were changed outside Fermix", ctx do
      start(ctx, restart_state: settings_of(ctx))
      change_outside(ctx)

      assert {:error, {:not_saved, {:external_change, ["computer_use"]}}} =
               ClaudeTerminalSwitch.turn_on()

      assert off_and_shut?(ctx)
      assert calls(ctx) == []
      refute File.exists?(Path.join(ctx.home, "device"))
    end

    # A turn takes a while, and a person may edit the file in it, this key too.
    test "is undone when the settings were changed outside meanwhile, and leaves that", ctx do
      start(ctx, [restart_state: settings_of(ctx)] ++ held(ctx))
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      turning = Task.async(&ClaudeTerminalSwitch.turn_on/0)
      installing = asks()
      machine = MachineFile.path(ctx.home)
      File.write!(machine, ConfigText.put(File.read!(machine), @table, @key, "true"))
      change_outside(ctx)
      changed = File.read!(machine)
      send(installing, :go_on)
      assert {:error, {:not_saved, {:external_change, _}}} = Task.await(turning, @work_ms)
      assert ClaudeTerminalSwitch.state() == :off
      refute File.exists?(ctx.socket)
      assert List.last(calls(ctx)) == @remove
      assert File.read!(machine) == changed
    end

    test "with no door asks nothing of Claude Code", ctx do
      no_room_for_a_door(ctx)
      start(ctx)
      assert {:error, {:door, {:mkdir, _reason}}} = ClaudeTerminalSwitch.turn_on()
      assert off_and_shut?(ctx)
      assert calls(ctx) == []
    end

    test "in a home with no room for a socket makes nothing there", ctx do
      deep = Path.join(ctx.home, String.duplicate("a", SocketPath.max_bytes()))
      System.put_env("FERMIX_HOME", deep)
      start(ctx)
      limit = SocketPath.max_bytes()

      assert {:error, {:door, {:path_too_long, _, ^limit}}} = ClaudeTerminalSwitch.turn_on()
      assert ClaudeTerminalSwitch.state() == :off
      assert calls(ctx) == []
      refute File.exists?(deep)
    end

    test "on a computer that never had claude, or a curl for the script, stays off", ctx do
      gone = Path.join(ctx.user, "gone")
      start(ctx, curl: gone)
      lists(ctx, [])
      assert {:error, {:curl_unavailable, ^gone}} = ClaudeTerminalSwitch.turn_on()
      assert off_and_shut?(ctx)
      File.rename!(ctx.claude, gone)
      # No Claude Code has a plugin to take out, so the log names no command of its.
      log = capture_log(fn -> send(self(), ClaudeTerminalSwitch.turn_on()) end)
      assert_receive {:error, :cli_unavailable}
      refute log =~ "marketplace remove"
      assert off_and_shut?(ctx)
    end

    test "is undone when Claude Code refuses a part of it, and says its words", ctx do
      start(ctx)
      lists(ctx, [])
      words = "Marketplace is blocked by your organization."
      ClaudePluginCli.answers(ctx.user, "install", 1, %{message: words, failureCode: "blocked"})

      assert {:error, {:command_failed, %{words: ^words}}} = ClaudeTerminalSwitch.turn_on()
      assert off_and_shut?(ctx)
      # The marketplace it had taken by then is one Claude Code no longer knows.
      assert calls(ctx) == [add(ctx), hd(@installs), @look, @remove]
    end

    test "is off though the undo cannot take the plugin out, and the log says how to", ctx do
      start(ctx)
      ClaudePluginCli.answers(ctx.user, "update", 1, %{message: "No."})
      ClaudePluginCli.answers(ctx.user, "list", 1, %{message: "Try again later."})
      log = capture_log(fn -> send(self(), ClaudeTerminalSwitch.turn_on()) end)
      assert_receive {:error, {:command_failed, %{command: "claude plugin update"}}}
      left = ClaudeTerminalSwitch.state()
      assert {:off, {:left, {:command_failed, %{words: "Try again later."}}}} = left
      assert off_and_shut?(ctx, left)
      refute @remove in calls(ctx)
      assert log =~ "Try again later."
      assert log =~ "`claude plugin marketplace remove fermix-approvals`"
      # Another home's plugin is not one to take out.
      lists(ctx, [elsewhere(ctx)])
      refute capture_log(&ClaudeTerminalSwitch.turn_on/0) =~ "marketplace remove"
      assert off_and_shut?(ctx)
    end

    test "is undone when the plugin it installed is not one that works", ctx do
      start(ctx)
      old = ours(ctx, %{version: "1.0.0-c0123"})
      nowhere = Map.delete(ours(ctx), :readFromFolder)

      for {row, standing, words} <- [
            {ours(ctx, %{errors: ["Hook load failed"]}), :unloadable, "Hook load failed"},
            {old, :enabled, nil},
            {nowhere, :enabled, nil},
            {elsewhere(ctx), :elsewhere, nil}
          ] do
        ClaudePluginCli.lists_after(ctx.user, "update", [row])

        assert {:error, {:plugin, %{standing: ^standing, words: ^words}}} =
                 ClaudeTerminalSwitch.turn_on()

        assert off_and_shut?(ctx)
      end
    end

    # The home is closed to a new file, which the lock on the settings is.
    test "is undone when it cannot be stored", ctx do
      File.mkdir_p!(Path.join(ctx.home, "device"))
      start(ctx)
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      File.chmod!(ctx.home, 0o500)
      answer = ClaudeTerminalSwitch.turn_on()
      File.chmod!(ctx.home, 0o700)
      assert {:error, {:not_saved, _reason}} = answer
      assert off_and_shut?(ctx)
      assert List.last(calls(ctx)) == @remove
      refute File.exists?(MachineFile.path(ctx.home))
    end

    test "takes the plugin over from another home, and one that fails first leaves it", ctx do
      start(ctx)
      lists(ctx, [elsewhere(ctx)])
      File.rename!(ctx.curl, ctx.curl <> "-away")
      assert {:error, {:curl_unavailable, _}} = ClaudeTerminalSwitch.turn_on()
      assert calls(ctx) == [@look]
      File.rename!(ctx.curl <> "-away", ctx.curl)
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      assert :ok = ClaudeTerminalSwitch.turn_on()
      assert ClaudeTerminalSwitch.state() == :on
    end

    test "again, while they are on, takes nothing away when it fails", ctx do
      turned_on(ctx)
      ClaudePluginCli.answers(ctx.user, "update", 1, %{message: "No."})
      assert {:error, {:command_failed, _} = reason} = ClaudeTerminalSwitch.turn_on()
      assert ClaudeTerminalSwitch.state() == {:not_working, reason}
      assert stored(ctx) == {:ok, "true"}
      assert asked(ctx) == "{}"
      refute @remove in calls(ctx)
    end

    test "again, while they are on, says why there is no door", ctx do
      turned_on(ctx)
      no_room_for_a_door(ctx)
      assert {:error, {:door, {:mkdir, _}} = reason} = ClaudeTerminalSwitch.turn_on()
      assert ClaudeTerminalSwitch.state() == {:not_working, reason}
      assert stored(ctx) == {:ok, "true"}
    end

    # Its longest way: all that turns it on, a failure at the end of that, and all
    # that undoes it. One deadline is for all of it.
    test "is no success when the door ended meanwhile, and leaves nothing on", ctx do
      start(ctx, held(ctx))
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      turning = Task.async(&ClaudeTerminalSwitch.turn_on/0)
      assert_receive {:scheduled, {:overdue, _}, deadline}
      send(asks(), :go)
      looking = asks()
      kill_door()
      send(looking, :go_on)
      assert Task.await(turning, @work_ms) == {:error, {:door, {:ended, :noproc}}}
      assert off_and_shut?(ctx)
      assert stored(ctx) == {:ok, "false"}
      assert calls(ctx) == [add(ctx)] ++ @installs ++ [@look, @look, @remove]
      assert length(calls(ctx)) * @command_ms + @rest_ms <= deadline
      refute_received {:scheduled, _message, _ms}
    end

    # The settings are written, and then the process that notes what this engine
    # wrote does not answer in time. The one asked for leave is another here, and
    # takes the write for one made outside, as it has no note of it either.
    test "is not stored when what follows the write fails, and no edit is made up", ctx do
      server = settings_of(ctx)
      start(ctx, restart_state: server)
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      settings = suspend_settings()
      turning = Task.async(&ClaudeTerminalSwitch.turn_on/0)

      overheard(settings, fn ->
        for _ <- 1..2, do: gives_up(settings, :record_persisted_baseline)
        assert {:error, {:not_saved, {:timeout, _}}} = Task.await(turning, @work_ms)
      end)

      :ok = :sys.resume(settings)
      assert stored(ctx) == {:ok, "false"}
      refute File.exists?(ctx.socket)
      assert List.last(calls(ctx)) == @remove
      assert RestartState.config_state() == :clear
      # That off was stored is not known for sure, so the next look sees to it.
      assert {:not_working, {:not_saved, _}} = ClaudeTerminalSwitch.state()
      :ok = RestartState.record_persisted_baseline(server: server)
      assert ClaudeTerminalSwitch.refresh() == :off
    end

    test "writes nothing over an approval that was given meanwhile", ctx do
      Application.put_env(:fermix_core, :harness, approved: false)
      start(ctx, held(ctx))
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      turning = Task.async(&ClaudeTerminalSwitch.turn_on/0)
      send(asks(), :go)
      looking = asks()
      :ok = ConfigStore.put_machine_table(ctx.home, @table, [{"approved", "true"}])
      Application.put_env(:fermix_core, :harness, approved: true)
      send(looking, :go)
      assert Task.await(turning, @work_ms) == :ok
      machine = File.read!(MachineFile.path(ctx.home))
      assert ConfigText.value(machine, @table, "approved") == {:ok, "true"}
      assert stored(ctx) == {:ok, "true"}
      assert Config.approved?()
    end

    test "goes on though who asked for it is gone", ctx do
      start(ctx, held(ctx))
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      start_supervised!({Task, &ClaudeTerminalSwitch.turn_on/0})
      installing = asks()
      :ok = stop_supervised(Task)
      refresh = joining()
      send(installing, :go_on)
      assert Task.await(refresh, @work_ms) == :on
      assert stored(ctx) == {:ok, "true"}
    end

    # A `claude` that never answers. What was begun stands as it was cut off.
    test "is ended by its deadline with the command that hangs, and undoes nothing", ctx do
      start(ctx)
      hanging = ClaudePluginCli.hang_seen(ctx.user)
      turning = Task.async(&ClaudeTerminalSwitch.turn_on/0)
      {:ok, command} = :gen_tcp.accept(hanging, @answer_ms)
      # It is connected before it has said a word, and may be ended in between.
      assert {:ok, "GET" <> _} = :gen_tcp.recv(command, 0, @answer_ms)
      assert ClaudeTerminalSwitch.state() == {:busy, :turning_on}
      assert ClaudeTerminalSwitch.turn_off() == {:error, :busy}
      send(ClaudeTerminalSwitch, overdue())
      assert Task.await(turning, @answer_ms) == {:error, :timed_out}
      # The command's end closes it.
      _rest = read(command, "")
      assert ClaudeTerminalSwitch.state() == {:not_working, :timed_out}
      assert Task.Supervisor.children(ClaudeTerminalSwitch.Tasks) == []
      assert asked(ctx) == "{}"
      refute File.exists?(MachineFile.path(ctx.home))
      # The next look finds off stored, and does the rest.
      ClaudePluginCli.hang_no_more(ctx.user)
      lists(ctx, [])
      assert ClaudeTerminalSwitch.refresh() == :off
      assert off_and_shut?(ctx)
      assert calls(ctx) == [add(ctx), @look, @remove]
    end
  end

  # A release's engine, in a home whose settings were saved, as its first start does.
  defp by_default(ctx, opts \\ []) do
    save(ctx)
    start(ctx, [by_default?: true] ++ opts)
  end

  defp save(ctx) do
    provider = "[fermix_core.agent]\nprovider = \"openai\"\n"
    File.write!(Path.join(ctx.home, "config.toml"), provider)
    # A save of Fermix's own, not an edit made outside it.
    :ok = RestartState.record_persisted_baseline()
  end

  # A standing without the command that Claude Code answered so.
  defp plain({:not_working, {:command_failed, %{words: words}}}),
    do: {:not_working, {:command_failed, %{words: words}}}

  # What asks for the next look of one that waits: of all that was scheduled, the last.
  defp next_look(last \\ nil) do
    receive do
      {:scheduled, {:again, _token} = again, 60_000} -> next_look(again)
      {:scheduled, {:overdue, _token}, _ms} -> next_look(last)
    after
      0 -> last
    end
  end

  # Whether the switch began to look when it was told that.
  defp looks?(message) do
    send(ClaudeTerminalSwitch, message)
    _heard = ClaudeTerminalSwitch.state()

    receive do
      {:scheduled, {:overdue, _token}, _ms} -> true
    after
      0 -> false
    end
  end

  describe "by itself, where nobody turned them on or off" do
    test "they come on once, with all that a turn does", ctx do
      lists(ctx, [])
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      by_default(ctx)
      assert ClaudeTerminalSwitch.refresh() == :on
      assert asked(ctx) == "{}"
      assert stored(ctx) == {:ok, "true"}
      assert calls(ctx) -- [@look, @look, @look, @look] == [add(ctx) | @installs]
      # What the owner then does in Claude Code counts, in the next engine too.
      :ok = stop_supervised(ClaudeTerminalSupervisor)
      lists(ctx, [])
      start(ctx, by_default?: true)
      assert ClaudeTerminalSwitch.refresh() == {:off, {:gone, :absent}}
      assert stored(ctx) == {:ok, "false"}
      assert ClaudeTerminalSwitch.refresh() == {:off, {:gone, :absent}}
      assert Enum.count(calls(ctx), &(&1 == add(ctx))) == 1
    end

    test "they stay off where the owner turned them off", ctx do
      store(ctx, false)
      by_default(ctx)
      assert ClaudeTerminalSwitch.refresh() == :off
      assert ClaudeTerminalSwitch.shown() == %{on?: false, state: :off, failed: nil}
      assert calls(ctx) == []
    end

    test "they wait for a home whose settings were saved, and for Claude Code", ctx do
      start(ctx, by_default?: true)
      assert ClaudeTerminalSwitch.refresh() == {:waiting, :new_home}
      waits = %{on?: true, state: {:waiting, :new_home}, failed: nil}
      assert ClaudeTerminalSwitch.shown() == waits
      refute File.exists?(MachineFile.path(ctx.home))
      # A service install's port, and the role a cancelled join leaves, are no save.
      :ok = ConfigStore.put_web_port(ctx.home, 4_100)
      :ok = ConfigStore.put_engine_role(ctx.home, :primary)
      assert ClaudeTerminalSwitch.refresh() == {:waiting, :new_home}
      assert calls(ctx) == []
      save(ctx)
      File.rename!(ctx.claude, ctx.claude <> "-away")
      first = next_look()
      assert looks?(first)
      assert ClaudeTerminalSwitch.refresh() == {:waiting, :cli_unavailable}
      second = next_look()
      # Of the looks so far only the last said when the next one is due.
      refute looks?(first)
      assert calls(ctx) == []
      refute File.exists?(ctx.socket)
      File.rename!(ctx.claude <> "-away", ctx.claude)
      lists(ctx, [])
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      assert looks?(second)
      assert ClaudeTerminalSwitch.refresh() == :on
      assert stored(ctx) == {:ok, "true"}
      # Nothing is waited for any more.
      assert next_look() == nil
      refute looks?(second)
    end

    test "they can be turned off while they wait, which is stored", ctx do
      File.rename!(ctx.claude, ctx.claude <> "-away")
      by_default(ctx)
      assert ClaudeTerminalSwitch.refresh() == {:waiting, :cli_unavailable}
      assert {:ok, {:left, :cli_unavailable}} = ClaudeTerminalSwitch.turn_off()
      assert stored(ctx) == {:ok, "false"}
      File.rename!(ctx.claude <> "-away", ctx.claude)
      assert ClaudeTerminalSwitch.refresh() == :off
      assert calls(ctx) == []
    end

    test "they leave another home its plugin, and store nothing", ctx do
      lists(ctx, [elsewhere(ctx)])
      by_default(ctx)
      assert ClaudeTerminalSwitch.refresh() == {:off, {:taken, :elsewhere}}
      assert %{on?: false, failed: nil} = ClaudeTerminalSwitch.shown()
      assert stored(ctx) == :absent
      assert Enum.uniq(calls(ctx)) == [@look]
      refute File.exists?(ctx.socket)
    end

    test "they are given up where they do not work, until the owner or an engine tries", ctx do
      lists(ctx, [])
      ClaudePluginCli.answers(ctx.user, "install", 1, %{message: "Not allowed here."})
      log = capture_log(fn -> by_default(ctx) && ClaudeTerminalSwitch.refresh() end)
      assert log =~ "could not be turned on"
      looked = ClaudeTerminalSwitch.state()
      assert {:off, {:given_up, {:command_failed, %{words: "Not allowed here."}}}} = looked
      assert ClaudeTerminalSwitch.shown() == %{on?: false, state: looked, failed: nil}
      assert List.last(calls(ctx)) == @remove
      assert stored(ctx) == :absent
      refute File.exists?(ctx.socket)
      # Nothing of it is done again, whoever looks and however often.
      done = calls(ctx)
      assert next_look() == nil
      assert ClaudeTerminalSwitch.refresh() == looked
      assert %{state: ^looked} = ClaudeTerminalSwitch.glance()
      assert calls(ctx) == done
      # The next engine tries again, and so does the owner.
      :ok = stop_supervised(ClaudeTerminalSupervisor)
      start(ctx, by_default?: true)
      assert ClaudeTerminalSwitch.refresh() == looked
      assert Enum.count(calls(ctx), &(&1 == add(ctx))) == 2
      ClaudePluginCli.answers(ctx.user, "install", 0, %{})
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      assert ClaudeTerminalSwitch.turn_on() == :ok
      assert stored(ctx) == {:ok, "true"}
    end

    test "they are tried a few times more where Claude Code could not be asked", ctx do
      ClaudePluginCli.answers(ctx.user, "list", 1, %{message: "Try again later."})
      by_default(ctx)
      failed = {:not_working, {:command_failed, %{words: "Try again later."}}}
      assert ^failed = plain(ClaudeTerminalSwitch.refresh())

      # The first look asked for one, and each that it asks for does, but the last.
      for _ <- 1..4 do
        assert looks?(next_look())
        assert ^failed = plain(ClaudeTerminalSwitch.refresh())
      end

      _last = next_look()
      assert ^failed = plain(ClaudeTerminalSwitch.refresh())
      assert next_look() == nil
      assert Enum.uniq(calls(ctx)) == [@look]
      # Any look that finds Claude Code answering turns them on all the same.
      lists(ctx, [])
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      assert ClaudeTerminalSwitch.refresh() == :on
    end

    test "they go on waiting after a turn of the owner's that was undone", ctx do
      File.rename!(ctx.claude, ctx.claude <> "-away")
      by_default(ctx)
      assert ClaudeTerminalSwitch.refresh() == {:waiting, :cli_unavailable}
      assert ClaudeTerminalSwitch.turn_on() == {:error, :cli_unavailable}
      assert %{on?: false, failed: {:turn_on, :cli_unavailable}} = ClaudeTerminalSwitch.shown()
      assert looks?(next_look())
      assert ClaudeTerminalSwitch.refresh() == {:waiting, :cli_unavailable}
    end

    test "they do not come back where the owner's off could not be stored", ctx do
      lists(ctx, [elsewhere(ctx)])
      by_default(ctx)
      assert ClaudeTerminalSwitch.refresh() == {:off, {:taken, :elsewhere}}
      lists(ctx, [])
      File.chmod!(ctx.home, 0o500)
      answer = ClaudeTerminalSwitch.turn_off()
      File.chmod!(ctx.home, 0o700)
      assert {:error, {:not_saved, _reason}} = answer
      assert stored(ctx) == :absent
      assert next_look() == nil
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      assert {:not_working, {:not_saved, _reason}} = ClaudeTerminalSwitch.refresh()
      refute add(ctx) in calls(ctx)
      assert ClaudeTerminalSwitch.turn_off() == {:ok, :removed}
      assert stored(ctx) == {:ok, "false"}
    end

    test "they do not come back where the owner's off was ended by its deadline", ctx do
      lists(ctx, [elsewhere(ctx)])
      by_default(ctx)
      assert ClaudeTerminalSwitch.refresh() == {:off, {:taken, :elsewhere}}
      hanging = ClaudePluginCli.hang_seen(ctx.user)
      turning = Task.async(&ClaudeTerminalSwitch.turn_off/0)
      {:ok, command} = :gen_tcp.accept(hanging, @answer_ms)
      assert {:ok, "GET" <> _} = :gen_tcp.recv(command, 0, @answer_ms)
      send(ClaudeTerminalSwitch, overdue())
      assert Task.await(turning, @answer_ms) == {:error, :timed_out}
      _rest = read(command, "")
      assert stored(ctx) == {:ok, "false"}
      ClaudePluginCli.hang_no_more(ctx.user)
      lists(ctx, [])
      assert ClaudeTerminalSwitch.refresh() == :off
      refute add(ctx) in calls(ctx)
    end

    test "they are not stored over an edit made while they were installed", ctx do
      save(ctx)
      lists(ctx, [])
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      start(ctx, [by_default?: true, restart_state: settings_of(ctx)] ++ held(ctx))
      send(asks(), :go)
      installing = asks()
      change_outside(ctx)
      changed = File.read!(MachineFile.path(ctx.home))
      send(installing, :go_on)

      assert {:off, {:given_up, {:not_saved, {:external_change, ["computer_use"]}}}} =
               ClaudeTerminalSwitch.refresh()

      assert File.read!(MachineFile.path(ctx.home)) == changed
      assert List.last(calls(ctx)) == @remove
      refute File.exists?(ctx.socket)
    end

    test "they are on though the write was not answered in time, once it was made", ctx do
      lists(ctx, [])
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      save(ctx)
      server = settings_of(ctx)
      settings = suspend_settings()
      start(ctx, by_default?: true, restart_state: server)

      overheard(settings, fn ->
        looking = Task.async(&ClaudeTerminalSwitch.refresh/0)
        gives_up(settings, :record_persisted_baseline)
        assert Task.await(looking, @work_ms) == :on
      end)

      assert stored(ctx) == {:ok, "true"}
      refute @remove in calls(ctx)
    end

    test "they are stored beside the approval this engine has", ctx do
      Application.put_env(:fermix_core, :harness, [])
      lists(ctx, [])
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      by_default(ctx)
      assert ClaudeTerminalSwitch.refresh() == :on
      machine = File.read!(MachineFile.path(ctx.home))
      assert ConfigText.value(machine, @table, "approved") == {:ok, "false"}
    end

    test "they do not come outside a release, which this build is", ctx do
      save(ctx)
      start(ctx)
      assert ClaudeTerminalSwitch.refresh() == :off
      assert calls(ctx) == []
    end

    test "they come in a release, and not where the home is on its server" do
      primary = %{role: :primary, primary: nil}
      assert ClaudeTerminalSwitch.by_default?(:prod, primary)
      assert ClaudeTerminalSwitch.by_default?(:prod, nil)
      refute ClaudeTerminalSwitch.by_default?(:prod, %{role: :device, primary: "server"})
      refute ClaudeTerminalSwitch.by_default?(:dev, primary)
    end
  end

  describe "turning them off" do
    setup ctx do
      turned_on(ctx)
      :ok
    end

    test "removes the plugin, shuts the door and is stored", ctx do
      assert ClaudeTerminalSwitch.turn_off() == {:ok, :removed}
      assert off_and_shut?(ctx)
      assert stored(ctx) == {:ok, "false"}
      assert Enum.take(calls(ctx), -2) == [@look, @remove]
      # The files stay for a session that is open.
      assert File.exists?(Path.join(ClaudeTerminalPlugin.dir(ctx.plugin), "ask"))
    end

    test "leaves another home's plugin where it is", ctx do
      lists(ctx, [elsewhere(ctx)])
      assert ClaudeTerminalSwitch.turn_off() == {:ok, {:left, :elsewhere}}
      assert off_and_shut?(ctx)
      assert stored(ctx) == {:ok, "false"}
      refute @remove in calls(ctx)
    end

    test "is off though Claude Code is gone, and says what it left", ctx do
      File.rename!(ctx.claude, ctx.claude <> "-away")
      assert ClaudeTerminalSwitch.turn_off() == {:ok, {:left, :cli_unavailable}}
      assert off_and_shut?(ctx)
      assert stored(ctx) == {:ok, "false"}
      # Once it is back, turning them off again takes the plugin out.
      File.rename!(ctx.claude <> "-away", ctx.claude)
      assert ClaudeTerminalSwitch.turn_off() == {:ok, :removed}
    end

    test "is off though Claude Code will not remove it, and keeps its words", ctx do
      ClaudePluginCli.answers(ctx.user, "marketplace-remove", 1, %{message: "Not today."})

      assert {:ok, {:left, {:command_failed, %{words: "Not today."}}} = left} =
               ClaudeTerminalSwitch.turn_off()

      assert off_and_shut?(ctx, {:off, left})
      # A look does not try again, and the next turn does.
      before = calls(ctx)
      assert ClaudeTerminalSwitch.refresh() == {:off, left}
      assert calls(ctx) == before
      ClaudePluginCli.answers(ctx.user, "marketplace-remove", 0, %{outcome: "ok"})
      assert ClaudeTerminalSwitch.turn_off() == {:ok, :removed}
      assert off_and_shut?(ctx)
    end

    test "is refused by a home whose settings were changed outside, and changes nothing", ctx do
      :ok = stop_supervised(ClaudeTerminalSupervisor)
      start(ctx, restart_state: settings_of(ctx))
      assert ClaudeTerminalSwitch.refresh() == :on
      change_outside(ctx)
      before = calls(ctx)
      assert {:error, {:not_saved, {:external_change, _}}} = ClaudeTerminalSwitch.turn_off()
      assert ClaudeTerminalSwitch.state() == :on
      assert asked(ctx) == "{}"
      assert calls(ctx) == before
      # The door is watched as it was before.
      switch_loses_door()
      assert ClaudeTerminalSwitch.state() == {:not_working, {:door, {:ended, :killed}}}
    end

    # The folder is closed, so the socket's file cannot be taken away.
    test "is no success while the door's file is there", ctx do
      device = Path.join(ctx.home, "device")
      File.chmod!(device, 0o500)
      answer = ClaudeTerminalSwitch.turn_off()
      File.chmod!(device, 0o700)
      assert {:error, {:door, {:remove, _}} = reason} = answer
      assert ClaudeTerminalSwitch.state() == {:not_working, reason}
      assert stored(ctx) == {:ok, "false"}
      assert ClaudeTerminalSwitch.refresh() == :off
      assert off_and_shut?(ctx)
    end

    # The file is written, and what notes that this engine wrote it has not answered.
    test "is finished by the next look when its deadline ends it in the write", ctx do
      :ok = stop_supervised(ClaudeTerminalSupervisor)
      start(ctx, restart_state: :nobody)
      assert ClaudeTerminalSwitch.refresh() == :on
      settings = suspend_settings()

      turning =
        overheard(settings, fn ->
          turning = Task.async(&ClaudeTerminalSwitch.turn_off/0)
          noted = :record_persisted_baseline
          assert_receive {:trace, ^settings, :receive, {:"$gen_call", _from, ^noted}}, @answer_ms
          turning
        end)

      assert ClaudeTerminalSwitch.state() == {:busy, :turning_off}
      send(ClaudeTerminalSwitch, overdue())
      assert Task.await(turning, @answer_ms) == {:error, :timed_out}
      :ok = :sys.resume(settings)
      assert ClaudeTerminalSwitch.state() == {:not_working, :timed_out}
      assert stored(ctx) == {:ok, "false"}
      refute File.exists?(ctx.socket)
      # It finds the lock on the settings free, and no plugin.
      lists(ctx, [])
      assert ClaudeTerminalSwitch.refresh() == :off
      assert off_and_shut?(ctx)
    end

    test "says so when it cannot be stored, with the door shut", ctx do
      File.chmod!(ctx.home, 0o500)
      answer = ClaudeTerminalSwitch.turn_off()
      File.chmod!(ctx.home, 0o700)
      assert {:error, {:not_saved, _} = reason} = answer
      assert ClaudeTerminalSwitch.state() == {:not_working, reason}
      refute File.exists?(ctx.socket)
      assert stored(ctx) == {:ok, "true"}
      # The next look finds on stored and no plugin.
      lists(ctx, [])
      assert ClaudeTerminalSwitch.refresh() == {:off, {:gone, :absent}}
    end
  end

  describe "an engine that starts with them on" do
    setup ctx do
      store_on(ctx)
      {:ok, _root} = ClaudeTerminalPlugin.write(Keyword.put(ctx.plugin, :curl, ctx.curl))
      :ok
    end

    test "opens the door and writes the script again before it looks", ctx do
      ask = Path.join(ClaudeTerminalPlugin.dir(ctx.plugin), "ask")
      written = File.read!(ask)
      File.write!(ask, "one from before an upgrade")
      lists(ctx, [ours(ctx)])
      assert started(ctx) == :on
      assert ClaudeTerminalSwitch.state() == :on
      assert asked(ctx) == "{}"
      assert File.read!(ask) == written
      assert calls(ctx) == [@look]
    end

    test "brings an old plugin, and one Claude Code cannot load, up to date once", ctx do
      for row <- [ours(ctx, %{version: "1.0.0-c0123"}), ours(ctx, %{errors: ["Not found."]})] do
        before = length(calls(ctx))
        lists(ctx, [row])
        ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
        assert started(ctx) == :on
        assert Enum.drop(calls(ctx), before) == [@look, add(ctx)] ++ @installs ++ [@look]
        :ok = stop_supervised(ClaudeTerminalSupervisor)
      end
    end

    test "installs one time, not two, when the plugin still does not load", ctx do
      words = "Hook load failed"
      lists(ctx, [ours(ctx, %{errors: [words]})])

      log =
        capture_log(fn ->
          assert {:not_working, {:plugin, %{standing: :unloadable, words: ^words}}} = started(ctx)
        end)

      assert log =~ words
      assert calls(ctx) == [@look, add(ctx)] ++ @installs ++ [@look]
      assert stored(ctx) == {:ok, "true"}
      assert asked(ctx) == "{}"
      # The door is watched all the same.
      switch_loses_door()
      assert ClaudeTerminalSwitch.state() == {:not_working, {:door, {:ended, :killed}}}
    end

    test "is off once the owner took the plugin out, or another home has it", ctx do
      for {rows, how} <- [
            {[], :absent},
            {[ours(ctx, %{enabled: false})], :disabled},
            {[elsewhere(ctx)], :elsewhere}
          ] do
        store_on(ctx)
        lists(ctx, rows)
        before = length(calls(ctx))
        off = {:off, {:gone, how}}

        log = capture_log(fn -> assert started(ctx) == off end)
        assert off_and_shut?(ctx, off)
        assert stored(ctx) == {:ok, "false"}
        assert Enum.drop(calls(ctx), before) == [@look]
        assert [_, _] = String.split(log, "requests are off now")
        :ok = stop_supervised(ClaudeTerminalSupervisor)
        # Why is told until the engine starts again.
        start(ctx)
        assert ClaudeTerminalSwitch.refresh() == :off
        :ok = stop_supervised(ClaudeTerminalSupervisor)
      end
    end

    # Nothing can say then whether they are on, so nothing is changed.
    test "keeps the door though the settings cannot be read any more", ctx do
      lists(ctx, [ours(ctx)])
      start(ctx)
      assert ClaudeTerminalSwitch.refresh() == :on
      before = calls(ctx)
      machine = MachineFile.path(ctx.home)
      File.chmod!(machine, 0o000)
      looked = ClaudeTerminalSwitch.refresh()
      turned = ClaudeTerminalSwitch.turn_on()
      File.chmod!(machine, 0o600)
      assert {:not_working, {:not_read, {:config, ^machine, :eacces}} = reason} = looked
      assert turned == {:error, reason}
      assert calls(ctx) == before
      assert asked(ctx) == "{}"
      assert ClaudeTerminalSwitch.refresh() == :on
    end

    test "keeps the door, and goes on, though the settings do not decode any more", ctx do
      lists(ctx, [ours(ctx)])
      start(ctx)
      assert ClaudeTerminalSwitch.refresh() == :on
      before = calls(ctx)
      door = door()
      switch = Process.whereis(ClaudeTerminalSwitch)
      machine = MachineFile.path(ctx.home)
      text = File.read!(machine)

      for bad <- undecodable(text) do
        File.write!(machine, bad)
        looked = ClaudeTerminalSwitch.refresh()
        assert {:not_working, {:not_read, {:config, ^machine, _words}} = reason} = looked
        assert ClaudeTerminalSwitch.turn_on() == {:error, reason}
        assert ClaudeTerminalSwitch.state() == looked
      end

      assert calls(ctx) == before
      assert door() == door
      assert asked(ctx) == "{}"
      File.write!(machine, text)
      assert ClaudeTerminalSwitch.refresh() == :on
      assert Process.whereis(ClaudeTerminalSwitch) == switch
    end

    # A session that is open has the hook, so its door stays.
    test "keeps the door though the look fails, and says why it does not work", ctx do
      ClaudePluginCli.answers(ctx.user, "list", 1, %{message: "Try again later."})
      start(ctx)

      assert {:not_working, {:command_failed, %{words: "Try again later."}}} =
               ClaudeTerminalSwitch.refresh()

      assert stored(ctx) == {:ok, "true"}
      assert asked(ctx) == "{}"

      File.rename!(ctx.claude, ctx.claude <> "-away")
      assert ClaudeTerminalSwitch.refresh() == {:not_working, :cli_unavailable}
      assert asked(ctx) == "{}"
      # What is as it was is not logged again.
      again = capture_log(fn -> send(self(), ClaudeTerminalSwitch.refresh()) end)
      assert_receive {:not_working, :cli_unavailable}
      refute again =~ "can't ask Fermix"

      # Nothing looks again by itself: the next look is one that is asked for.
      File.rename!(ctx.claude <> "-away", ctx.claude)
      lists(ctx, [ours(ctx)])
      assert ClaudeTerminalSwitch.state() == {:not_working, :cli_unavailable}
      assert ClaudeTerminalSwitch.refresh() == :on
    end

    test "is not held up by a look that never ends", ctx do
      start(ctx, held(ctx))
      _never_let_go = asks()
      assert ClaudeTerminalSwitch.state() == {:busy, :checking}
      assert_receive {:scheduled, {:overdue, _} = overdue, _ms}
      refresh = joining()
      send(ClaudeTerminalSwitch, overdue)
      assert Task.await(refresh, @answer_ms) == {:not_working, :timed_out}
      assert stored(ctx) == {:ok, "true"}
      assert asked(ctx) == "{}"
      # Who asked for the look is told the same as who waited for it.
      refresh = Task.async(&ClaudeTerminalSwitch.refresh/0)
      assert_receive {:scheduled, {:overdue, _} = next, _ms}
      # The deadline of what is over is not this one's.
      send(ClaudeTerminalSwitch, overdue)
      assert ClaudeTerminalSwitch.state() == {:busy, :checking}
      send(ClaudeTerminalSwitch, next)
      assert Task.await(refresh, @answer_ms) == {:not_working, :timed_out}
    end

    test "a look that breaks is a reason too, and ends nothing", ctx do
      start(ctx, find_executable: fn "claude" -> raise "an invented defect" end)
      switch = Process.whereis(ClaudeTerminalSwitch)
      assert capture_log(fn -> send(self(), ClaudeTerminalSwitch.refresh()) end) =~ "defect"
      assert_receive {:not_working, {:stopped, _reason}}
      assert Process.whereis(ClaudeTerminalSwitch) == switch
    end

    test "a home with no room for a socket, or with a door already, is a reason", ctx do
      door = [name: nil, fermix_home: ctx.home, source: TerminalSource.new()]
      start_supervised!({TerminalDoor, door})
      start(ctx)
      other = ctx.socket

      assert ClaudeTerminalSwitch.refresh() ==
               {:not_working, {:door, {:another_terminal_door_running, other}}}

      :ok = stop_supervised(ClaudeTerminalSupervisor)
      deep = Path.join(ctx.home, String.duplicate("a", SocketPath.max_bytes()))
      System.put_env("FERMIX_HOME", deep)
      ctx = %{ctx | home: deep}
      store_on(ctx)
      start(ctx)
      limit = SocketPath.max_bytes()
      assert {:not_working, {:door, {:path_too_long, _, ^limit}}} = ClaudeTerminalSwitch.refresh()
      assert stored(ctx) == {:ok, "true"}
    end
  end

  describe "looking again" do
    setup ctx do
      turned_on(ctx)
      :ok
    end

    # As an edit by hand leaves it.
    test "goes by what is stored though they were off until now", ctx do
      assert {:ok, :removed} = ClaudeTerminalSwitch.turn_off()
      store_on(ctx)
      lists(ctx, [ours(ctx)])
      assert ClaudeTerminalSwitch.state() == :off
      assert ClaudeTerminalSwitch.refresh() == :on
      assert asked(ctx) == "{}"
    end

    test "finds what the owner did in Claude Code, and says so until the next turn", ctx do
      lists(ctx, [ours(ctx, %{enabled: false})])
      assert ClaudeTerminalSwitch.state() == :on
      off = {:off, {:gone, :disabled}}
      assert ClaudeTerminalSwitch.refresh() == off
      assert off_and_shut?(ctx, off)
      refute @remove in calls(ctx)
      before = calls(ctx)
      assert ClaudeTerminalSwitch.refresh() == off
      assert calls(ctx) == before
      assert ClaudeTerminalSwitch.turn_off() == {:ok, :removed}
      assert off_and_shut?(ctx)
    end

    test "says why they went off again once the settings can be read again", ctx do
      lists(ctx, [ours(ctx, %{enabled: false})])
      off = {:off, {:gone, :disabled}}
      assert ClaudeTerminalSwitch.refresh() == off
      before = calls(ctx)
      machine = MachineFile.path(ctx.home)
      File.chmod!(machine, 0o000)
      looked = ClaudeTerminalSwitch.refresh()
      File.chmod!(machine, 0o600)
      assert looked == {:not_working, {:not_read, {:config, machine, :eacces}}}
      assert ClaudeTerminalSwitch.refresh() == off
      assert calls(ctx) == before
    end

    # What was on has a plugin to take out.
    test "takes the plugin out where off is stored since the settings could be read", ctx do
      machine = MachineFile.path(ctx.home)
      File.chmod!(machine, 0o000)
      looked = ClaudeTerminalSwitch.refresh()
      File.chmod!(machine, 0o600)
      assert {:not_working, {:not_read, _}} = looked
      store(ctx, false)
      assert ClaudeTerminalSwitch.refresh() == :off
      assert off_and_shut?(ctx)
      assert List.last(calls(ctx)) == @remove
    end

    test "keeps the door it has, also where its file was taken away", ctx do
      door = door()
      assert ClaudeTerminalSwitch.refresh() == :on
      assert door() == door
      File.rename!(ctx.socket, ctx.socket <> "-away")
      assert ClaudeTerminalSwitch.refresh() == :on
      assert door() == door
      assert asked(ctx) == "{}"
    end

    test "and a turn leave a door alone that tries again by itself", ctx do
      door = door()
      :ok = Supervisor.stop(:sys.get_state(door).listener)
      no_room_for_a_door(ctx)
      before = calls(ctx)
      assert {:not_working, {:door, _why}} = ClaudeTerminalSwitch.refresh()
      assert {:error, {:door, _why}} = ClaudeTerminalSwitch.turn_on()
      assert {:not_working, {:door, _why}} = ClaudeTerminalSwitch.state()
      assert door() == door
      assert calls(ctx) == before
      assert stored(ctx) == {:ok, "true"}
      # Once there is room again it listens by itself, and the next look finds it.
      room_for_a_door(ctx)

      with retry when is_reference(retry) <- :sys.get_state(door).retry,
           do: send(door, {:listen, retry})

      assert ClaudeTerminalSwitch.refresh() == :on
      assert door() == door
      assert asked(ctx) == "{}"
    end

    test "follows what is stored, and keeps what Claude Code did not take out", ctx do
      store(ctx, false)
      assert ClaudeTerminalSwitch.refresh() == :off
      assert off_and_shut?(ctx)
      assert List.last(calls(ctx)) == @remove
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      assert :ok = ClaudeTerminalSwitch.turn_on()
      store(ctx, false)
      ClaudePluginCli.answers(ctx.user, "list", 1, %{message: "Try again later."})
      log = capture_log(fn -> send(self(), ClaudeTerminalSwitch.refresh()) end)
      assert_receive {:off, {:left, {:command_failed, %{words: "Try again later."}}}} = left
      assert off_and_shut?(ctx, left)
      assert log =~ "marketplace remove"
    end
  end

  # A row of the settings is read whenever an app draws it, so a read starts looks.
  describe "a turn that comes while a look runs" do
    setup ctx do
      store_on(ctx)
      lists(ctx, [ours(ctx)])
      start(ctx, held(ctx))
      %{looking: asks()}
    end

    test "waits for it and is not refused, and a second one is", ctx do
      turning = queued(:turn_off)
      assert ClaudeTerminalSwitch.state() == {:busy, :turning_off}
      assert ClaudeTerminalSwitch.turn_on() == {:error, :busy}
      refresh = joining()
      send(ctx.looking, :go_on)
      # Who waited for the look is told what it found, before the turn.
      assert Task.await(refresh, @work_ms) == :on
      send(asks(), :go_on)
      assert Task.await(turning, @work_ms) == {:ok, :removed}
      assert off_and_shut?(ctx)
      assert calls(ctx) == [@look, @look, @remove]
    end

    test "waits no longer than the look may take", ctx do
      turning = queued(:turn_on)
      assert ClaudeTerminalSwitch.state() == {:busy, :turning_on}
      send(ClaudeTerminalSwitch, overdue())
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      send(asks(), :go_on)
      assert Task.await(turning, @work_ms) == :ok
      assert ClaudeTerminalSwitch.state() == :on
    end
  end

  # The clock of the looks that a read lets run, which the test moves.
  describe "what a row that shows them is told" do
    setup do
      clock = :counters.new(1, [])
      %{clock: clock, now: [now: fn -> :counters.get(clock, 1) end]}
    end

    test "is off where nobody ever turned them on, and Claude Code is asked nothing", ctx do
      start(ctx, ctx.now)
      fresh = %{on?: false, state: :off, failed: nil}
      assert ClaudeTerminalSwitch.shown() == fresh
      :counters.add(ctx.clock, 1, @between_looks_ms)
      assert ClaudeTerminalSwitch.glance() == fresh
      assert ClaudeTerminalSwitch.state() == :off
      assert calls(ctx) == []
      refute File.exists?(MachineFile.path(ctx.home))
    end

    test "is what is held, and lets a look run at most once in a while", ctx do
      store_on(ctx)
      lists(ctx, [ours(ctx)])
      assert started(ctx, ctx.now) == :on
      # The switch has read the clock for the look that is over.
      assert ClaudeTerminalSwitch.state() == :on
      on = %{on?: true, state: :on, failed: nil}
      lists(ctx, [ours(ctx, %{enabled: false})])
      :counters.add(ctx.clock, 1, @between_looks_ms - 1)
      assert ClaudeTerminalSwitch.glance() == on
      assert ClaudeTerminalSwitch.state() == :on
      :counters.add(ctx.clock, 1, 1)
      # What only reads lets none run.
      assert ClaudeTerminalSwitch.shown() == on
      assert ClaudeTerminalSwitch.state() == :on
      # The answer comes while the look stands still.
      assert ClaudeTerminalSwitch.glance() == on
      looking = asks()
      assert ClaudeTerminalSwitch.state() == {:busy, :checking}
      assert ClaudeTerminalSwitch.glance() == on
      refresh = joining()
      send(looking, :go_on)
      off = {:off, {:gone, :disabled}}
      assert Task.await(refresh, @work_ms) == off
      assert ClaudeTerminalSwitch.glance() == %{on?: false, state: off, failed: nil}
      assert calls(ctx) == [@look, @look]
    end

    # An engine that starts, or a switch that was started again, holds nothing yet.
    test "is what is stored until the first look has ended, whatever becomes of it", ctx do
      store_on(ctx)
      start(ctx, held(ctx))
      _looking = asks()
      assert ClaudeTerminalSwitch.state() == {:busy, :checking}
      first = %{on?: true, state: {:busy, :checking}, failed: nil}
      assert ClaudeTerminalSwitch.shown() == first
      assert ClaudeTerminalSwitch.glance() == first
      # An edit by hand meanwhile, and one that leaves the file saying nothing.
      machine = MachineFile.path(ctx.home)
      text = File.read!(machine)
      store(ctx, false)
      assert ClaudeTerminalSwitch.shown() == %{first | on?: false}
      File.write!(machine, "fermix_core = 5\n")
      assert ClaudeTerminalSwitch.shown() == first
      File.write!(machine, text)
      refresh = joining()
      assert ClaudeTerminalSwitch.state() == {:busy, :checking}
      send(ClaudeTerminalSwitch, overdue())
      assert Task.await(refresh, @answer_ms) == {:not_working, :timed_out}
      ended = %{on?: true, state: {:not_working, :timed_out}, failed: nil}
      assert ClaudeTerminalSwitch.shown() == ended
    end

    test "is where a turn that runs is going", ctx do
      start(ctx, held(ctx))
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      turning = Task.async(&ClaudeTerminalSwitch.turn_on/0)
      installing = asks()
      assert %{on?: true, state: {:busy, :turning_on}} = ClaudeTerminalSwitch.glance()
      send(installing, :go_on)
      assert Task.await(turning, @work_ms) == :ok
      turning = Task.async(&ClaudeTerminalSwitch.turn_off/0)
      removing = asks()
      assert %{on?: false, state: {:busy, :turning_off}} = ClaudeTerminalSwitch.glance()
      send(removing, :go_on)
      assert Task.await(turning, @work_ms) == {:ok, :removed}
    end

    # Who asked may have stopped waiting by then.
    test "says why the last turn failed, until the next one", ctx do
      start(ctx, ctx.now)
      File.rename!(ctx.claude, ctx.claude <> "-away")
      log = capture_log(fn -> send(self(), ClaudeTerminalSwitch.turn_on()) end)
      assert_receive {:error, :cli_unavailable}
      assert log =~ "could not be turned on: :cli_unavailable"
      failed = %{on?: false, state: :off, failed: {:turn_on, :cli_unavailable}}
      assert ClaudeTerminalSwitch.shown() == failed
      :counters.add(ctx.clock, 1, @between_looks_ms)
      assert ClaudeTerminalSwitch.glance() == failed
      File.rename!(ctx.claude <> "-away", ctx.claude)
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      assert ClaudeTerminalSwitch.turn_on() == :ok
      assert ClaudeTerminalSwitch.shown() == %{on?: true, state: :on, failed: nil}
    end

    test "says why turning them off failed, also once a look found them on again", ctx do
      store_on(ctx)
      lists(ctx, [ours(ctx)])
      assert started(ctx, ctx.now ++ [restart_state: settings_of(ctx)]) == :on
      assert ClaudeTerminalSwitch.state() == :on
      change_outside(ctx)
      assert {:error, {:not_saved, _} = why} = ClaudeTerminalSwitch.turn_off()
      failed = %{on?: true, state: :on, failed: {:turn_off, why}}
      assert ClaudeTerminalSwitch.shown() == failed
      :counters.add(ctx.clock, 1, @between_looks_ms)
      assert ClaudeTerminalSwitch.glance() == failed
      looking = asks()
      refresh = joining()
      send(looking, :go_on)
      assert Task.await(refresh, @work_ms) == :on
      assert ClaudeTerminalSwitch.shown() == failed
    end

    test "nor of one that failed before a look found it otherwise", ctx do
      start(ctx, held(ctx) ++ [restart_state: settings_of(ctx)])
      change_outside(ctx)
      assert {:error, {:not_saved, _}} = ClaudeTerminalSwitch.turn_on()
      assert %{failed: {:turn_on, {:not_saved, _}}} = ClaudeTerminalSwitch.shown()
      # As an edit by hand leaves it.
      store_on(ctx)
      lists(ctx, [ours(ctx)])
      refresh = Task.async(&ClaudeTerminalSwitch.refresh/0)
      send(asks(), :go_on)
      assert Task.await(refresh, @work_ms) == :on
      assert ClaudeTerminalSwitch.shown() == %{on?: true, state: :on, failed: nil}
    end

    test "is on where that is stored and does not work, and as it was where none can say", ctx do
      store_on(ctx)
      File.rename!(ctx.claude, ctx.claude <> "-away")
      start(ctx)
      machine = MachineFile.path(ctx.home)
      text = File.read!(machine)
      assert ClaudeTerminalSwitch.refresh() == {:not_working, :cli_unavailable}
      assert ClaudeTerminalSwitch.shown().on?
      File.write!(machine, "fermix_core = 5\n")
      assert {:not_working, {:not_read, _}} = ClaudeTerminalSwitch.refresh()
      assert ClaudeTerminalSwitch.shown().on?
      # A home whose switch was off when its file could still be read.
      :ok = stop_supervised(ClaudeTerminalSupervisor)
      File.write!(machine, text)
      store(ctx, false)
      start(ctx)
      assert ClaudeTerminalSwitch.refresh() == :off
      File.write!(machine, "fermix_core = 5\n")
      assert {:not_working, {:not_read, _}} = ClaudeTerminalSwitch.refresh()
      refute ClaudeTerminalSwitch.shown().on?
    end
  end

  # The asker's own limit, which the test's is too short for any turn.
  describe "a turn for an asker who waits only so long" do
    test "goes on without them, who are told that it does", ctx do
      start(ctx, held(ctx))
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      going = %{on?: true, state: {:busy, :turning_on}, failed: nil}
      assert ClaudeTerminalSwitch.turn_within(:turn_on, 1) == going
      installing = asks()
      refresh = joining()
      assert ClaudeTerminalSwitch.turn_within(:turn_off, @answer_ms) == {:error, :busy}
      send(installing, :go_on)
      assert Task.await(refresh, @work_ms) == :on
      assert stored(ctx) == {:ok, "true"}
    end

    # The switch hears of both and answers neither in time.
    test "is told nothing of it where the switch does not say how it stands", ctx do
      start(ctx, held(ctx))
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      switch = Process.whereis(ClaudeTerminalSwitch)
      :ok = :sys.suspend(switch)

      turning =
        overheard(switch, fn ->
          turning = Task.async(ClaudeTerminalSwitch, :turn_within, [:turn_on, 1])
          gives_up(switch, :shown)
          turning
        end)

      assert Task.await(turning, @answer_ms) == {:error, :no_answer}
      :ok = :sys.resume(switch)
      installing = asks()
      refresh = joining()
      send(installing, :go_on)
      assert Task.await(refresh, @work_ms) == :on
    end

    # A limit of the size of a turn's own deadline, so no turn outlasts it.
    test "is answered with how it stands once it is done, or with why it failed", ctx do
      start(ctx)
      ClaudePluginCli.answers(ctx.user, "update", 1, %{message: "No."})
      limit = @command_ms * 6 + @rest_ms

      assert {:error, {:command_failed, %{words: "No."}}} =
               ClaudeTerminalSwitch.turn_within(:turn_on, limit)

      ClaudePluginCli.answers(ctx.user, "update", 0, %{outcome: "ok"})
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      on = %{on?: true, state: :on, failed: nil}
      assert ClaudeTerminalSwitch.turn_within(:turn_on, limit) == on
      ClaudePluginCli.answers(ctx.user, "marketplace-remove", 1, %{message: "Not today."})
      off = ClaudeTerminalSwitch.turn_within(:turn_off, limit)
      assert %{on?: false, state: {:off, {:left, {:command_failed, _}}}, failed: nil} = off
    end
  end

  # Its key is the switch's alone to write, and the file alone says what is stored:
  # a save of the settings goes by a snapshot of them that may be older.
  describe "a save of the settings" do
    test "written before they were turned on and applied after leaves them on", ctx do
      opened = ConfigStore.current_snapshot()
      approving = put_in(opened, [:fermix_core, :harness, :approved], false)
      {:ok, written} = ConfigStore.save_changes(approving, opened, supervised: false)
      turned_on(ctx)
      # What `ConfigStore.apply_snapshot/2` does with this table.
      Application.put_env(:fermix_core, :harness, Keyword.fetch!(written.fermix_core, :harness))
      assert ClaudeTerminalSwitch.refresh() == :on
      assert stored(ctx) == {:ok, "true"}
      assert asked(ctx) == "{}"
    end

    test "of an older snapshot turns them neither off nor on", ctx do
      older = ConfigStore.current_snapshot()
      turned_on(ctx)
      :ok = ConfigStore.save_snapshot(older, supervised: false)
      assert stored(ctx) == {:ok, "true"}
      assert ClaudeTerminalSwitch.refresh() == :on

      on = put_in(older, [:fermix_core, :harness, :claude_terminal_requests], true)
      assert ClaudeTerminalSwitch.turn_off() == {:ok, :removed}
      :ok = ConfigStore.save_snapshot(on, supervised: false)
      assert stored(ctx) == {:ok, "false"}
      assert ClaudeTerminalSwitch.refresh() == :off
    end

    test "leaves in application environment is not what the switch goes by", ctx do
      turned_on(ctx)
      harness = [approved: true, claude_terminal_requests: false]
      Application.put_env(:fermix_core, :harness, harness)
      assert ClaudeTerminalSwitch.refresh() == :on
      # Nor does a turn: one that fails while they are on takes nothing away.
      ClaudePluginCli.answers(ctx.user, "update", 1, %{message: "No."})
      assert {:error, {:command_failed, _}} = ClaudeTerminalSwitch.turn_on()
      refute @remove in calls(ctx)

      assert ClaudeTerminalSwitch.turn_off() == {:ok, :removed}
      harness = Keyword.put(harness, :claude_terminal_requests, true)
      Application.put_env(:fermix_core, :harness, harness)
      before = calls(ctx)
      assert ClaudeTerminalSwitch.refresh() == :off
      # Nor an engine that starts.
      :ok = stop_supervised(ClaudeTerminalSupervisor)
      start(ctx)
      assert ClaudeTerminalSwitch.state() == :off
      assert calls(ctx) == before
    end
  end

  describe "a door that ends by itself" do
    test "is told of once, and opened by the next look", ctx do
      turned_on(ctx)
      door = door()
      doors = Process.whereis(ClaudeTerminalSwitch.Doors)

      log =
        capture_log(fn ->
          overheard(doors, fn ->
            switch_loses_door()
            assert_receive {:trace, ^doors, :receive, {:EXIT, ^door, :killed}}
          end)
        end)

      assert ClaudeTerminalSwitch.state() == {:not_working, {:door, {:ended, :killed}}}
      assert DynamicSupervisor.which_children(doors) == []
      assert [_, _] = String.split(log, "can't ask Fermix")
      assert stored(ctx) == {:ok, "true"}
      assert ClaudeTerminalSwitch.refresh() == :on
      assert asked(ctx) == "{}"
      # And by a turn, as by a look.
      switch_loses_door()
      assert :ok = ClaudeTerminalSwitch.turn_on()
      assert asked(ctx) == "{}"
    end

    test "during a look leaves no on behind", ctx do
      store_on(ctx)
      lists(ctx, [ours(ctx)])
      start(ctx, held(ctx))
      looking = asks()
      refresh = joining()
      kill_door()
      send(looking, :go)
      ended = {:not_working, {:door, {:ended, :noproc}}}
      assert Task.await(refresh, @work_ms) == ended
      assert ClaudeTerminalSwitch.state() == ended
    end

    test "or does not answer in time is a reason, and one that lives stays", ctx do
      turned_on(ctx)
      door = door()
      :ok = :sys.suspend(door)

      turning =
        overheard(door, fn ->
          turning = Task.async(&ClaudeTerminalSwitch.turn_on/0)
          gives_up(door, :ensure_listening)
          turning
        end)

      assert Task.await(turning, @answer_ms) == {:error, {:door, :no_answer}}
      :ok = :sys.resume(door)
      assert door() == door
      # It is watched, though it does not work.
      switch_loses_door()
      assert ClaudeTerminalSwitch.state() == {:not_working, {:door, {:ended, :killed}}}
    end

    test "during a turn that is refused is told of too", ctx do
      turned_on(ctx)
      :ok = stop_supervised(ClaudeTerminalSupervisor)
      name = settings_of(ctx)
      start(ctx, restart_state: name)
      assert ClaudeTerminalSwitch.refresh() == :on
      change_outside(ctx)
      server = Process.whereis(name)
      :ok = :sys.suspend(server)

      turning =
        overheard(server, fn ->
          turning = Task.async(&ClaudeTerminalSwitch.turn_off/0)

          assert_receive {:trace, ^server, :receive, {:"$gen_call", _from, :fresh_config_state}},
                         @answer_ms

          turning
        end)

      kill_door()
      :ok = :sys.resume(server)
      assert {:error, {:not_saved, {:external_change, _}}} = Task.await(turning, @answer_ms)
      assert ClaudeTerminalSwitch.state() == {:not_working, {:door, {:ended, :noproc}}}
    end
  end

  # The event names no switch: there is one, and no test runs beside this one.
  defp points do
    receive do
      {:telemetry, _event, measured, meta} -> [{measured, meta} | points()]
    after
      0 -> []
    end
  end

  # What a turn, or a look, is counted as, and all that is said of it.
  defp point(asked, outcome, reason),
    do: [{%{count: 1}, %{agent: "code", asked: asked, outcome: outcome, reason: reason}}]

  describe "what telemetry is told" do
    setup do
      TelemetryCapture.attach([[:fermix, :code, :terminal_switch]], agent: "code")
      :ok
    end

    test "is one point for each turn, by what came of it", ctx do
      turned_on(ctx)
      assert points() == point(:turn_on, :on, nil)
      ClaudePluginCli.answers(ctx.user, "update", 1, %{message: "No."})
      assert {:error, {:command_failed, _}} = ClaudeTerminalSwitch.turn_on()
      assert points() == point(:turn_on, :not_working, :command_failed)
      assert ClaudeTerminalSwitch.turn_off() == {:ok, :removed}
      assert points() == point(:turn_off, :off, nil)
      assert {:error, {:command_failed, _}} = ClaudeTerminalSwitch.turn_on()
      assert points() == point(:turn_on, :off, :command_failed)
      ClaudePluginCli.answers(ctx.user, "marketplace-remove", 1, %{message: "Not today."})
      assert {:ok, {:left, _}} = ClaudeTerminalSwitch.turn_off()
      assert points() == point(:turn_off, :off, :left)
    end

    test "is one for a turn that is refused, or cut off", ctx do
      start(ctx, [restart_state: settings_of(ctx)] ++ held(ctx))
      turning = Task.async(&ClaudeTerminalSwitch.turn_on/0)
      _held = asks()
      assert ClaudeTerminalSwitch.turn_off() == {:error, :busy}
      assert points() == point(:turn_off, :refused, :busy)
      send(ClaudeTerminalSwitch, overdue())
      assert Task.await(turning, @answer_ms) == {:error, :timed_out}
      assert points() == point(:turn_on, :cut_off, :timed_out)
      change_outside(ctx)
      assert {:error, {:not_saved, {:external_change, _}}} = ClaudeTerminalSwitch.turn_off()
      assert points() == point(:turn_off, :refused, :not_saved)
    end

    test "is one for the look that turned them on by itself, and none for the next", ctx do
      lists(ctx, [])
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      by_default(ctx)
      assert ClaudeTerminalSwitch.refresh() == :on
      assert ClaudeTerminalSwitch.refresh() == :on
      assert points() == point(:look, :on, :by_default)
    end

    test "is one for a look that gave it up, and none for the next", ctx do
      lists(ctx, [])
      ClaudePluginCli.answers(ctx.user, "install", 1, %{message: "Not allowed here."})
      by_default(ctx)
      assert {:off, {:given_up, _why}} = ClaudeTerminalSwitch.refresh()
      assert {:off, {:given_up, _why}} = ClaudeTerminalSwitch.refresh()
      assert points() == point(:look, :not_working, :command_failed)
    end

    test "is none for a look, but for one that turned them off by itself", ctx do
      store_on(ctx)
      lists(ctx, [ours(ctx)])
      start(ctx)
      assert ClaudeTerminalSwitch.refresh() == :on
      ClaudePluginCli.answers(ctx.user, "list", 1, %{message: "Try again later."})
      assert {:not_working, _} = ClaudeTerminalSwitch.refresh()
      assert points() == []
      lists(ctx, [elsewhere(ctx)])
      off = {:off, {:gone, :elsewhere}}
      assert ClaudeTerminalSwitch.refresh() == off
      assert points() == point(:look, :off, :elsewhere)
      assert ClaudeTerminalSwitch.refresh() == off
      assert points() == []
    end
  end

  # As the coding runtime holds it, with a child after it whose restart would show.
  test "one that is killed is started again, alone, and finds what is stored", ctx do
    store_on(ctx)
    lists(ctx, [ours(ctx)])
    after_it = %{id: :after_it, start: {Agent, :start_link, [fn -> :there end]}}
    children = [{ClaudeTerminalSupervisor, ctx.opts}, after_it]

    parent = %{
      id: :parent,
      start: {Supervisor, :start_link, [children, [strategy: :rest_for_one]]}
    }

    parent = start_supervised!(parent)
    children = Supervisor.which_children(parent)
    assert ClaudeTerminalSwitch.refresh() == :on
    %{child: tree} = children |> guard() |> :sys.get_state()
    switch = Process.whereis(ClaudeTerminalSwitch)

    overheard(tree, fn ->
      Process.exit(switch, :kill)
      assert_receive {:trace, ^tree, :receive, {:EXIT, ^switch, :killed}}
    end)

    {_, again, _, _} = List.keyfind(Supervisor.which_children(tree), ClaudeTerminalSwitch, 0)
    assert is_pid(again) and again != switch
    assert ClaudeTerminalSwitch.refresh() == :on
    assert asked(ctx) == "{}"
    assert Supervisor.which_children(parent) == children
  end

  defp guard(children) do
    {_, guard, _, _} = List.keyfind(children, ClaudeTerminalSupervisor, 0)
    guard
  end

  # Ends the switch's tree as its supervisor does once its limit is spent, and
  # answers with what the guard waits to be told.
  defp give_up(guard) do
    %{child: tree} = :sys.get_state(guard)

    overheard(guard, fn ->
      :ok = Supervisor.stop(tree, :shutdown)
      assert_receive {:trace, ^guard, :receive, {:EXIT, ^tree, :shutdown}}
    end)

    assert %{retry: token} = :sys.get_state(guard)
    {:retry, token}
  end

  # The runtime a daemon has, with nothing stored as on and no session, so nothing
  # in it asks a coding CLI. It would itself end with a fourth child within a minute.
  test "a switch that gives up again and again ends nothing in the coding runtime" do
    assert {:ok, {%{strategy: :one_for_all, intensity: 3, period: 60}, _}} =
             ClaudeTerminalSupervisor.init([])

    Application.put_env(:fermix_core, :harness, [])
    start_supervised!(Executor.Supervisor)
    runtime = Process.whereis(Executor.Supervisor)
    children = Supervisor.which_children(runtime)
    guard = guard(children)

    capture_log(fn ->
      for _ <- 1..4 do
        retry = give_up(guard)
        assert ClaudeTerminalSwitch.state() == {:error, :not_running}
        send(guard, retry)
        assert %{child: _tree} = :sys.get_state(guard)
        assert ClaudeTerminalSwitch.state() == :off
      end
    end)

    assert Process.whereis(Executor.Supervisor) == runtime
    assert Supervisor.which_children(runtime) == children
  end

  test "a caller is told whether it stopped as it waited, or never answered", ctx do
    start(ctx, held(ctx))
    turning = Task.async(&ClaudeTerminalSwitch.turn_on/0)
    _held = asks()
    :ok = stop_supervised(ClaudeTerminalSupervisor)
    assert Task.await(turning, @answer_ms) == {:error, {:stopped, :shutdown}}

    start(ctx)
    switch = Process.whereis(ClaudeTerminalSwitch)
    :ok = :sys.suspend(switch)

    overheard(switch, fn ->
      looking = Task.async(&ClaudeTerminalSwitch.state/0)
      gives_up(switch, :state)
      assert Task.await(looking, @answer_ms) == {:error, :timed_out}
    end)

    :ok = :sys.resume(switch)
  end

  test "where no engine runs, each of them says so and none opens a door", ctx do
    not_running = {:error, :not_running}
    assert ClaudeTerminalSwitch.state() == not_running
    assert ClaudeTerminalSwitch.refresh() == not_running
    assert ClaudeTerminalSwitch.turn_on() == not_running
    assert ClaudeTerminalSwitch.turn_off() == not_running
    assert ClaudeTerminalSwitch.shown() == not_running
    assert ClaudeTerminalSwitch.glance() == not_running
    assert ClaudeTerminalSwitch.turn_within(:turn_on, 1) == not_running
    refute File.exists?(ctx.socket)
  end
end
