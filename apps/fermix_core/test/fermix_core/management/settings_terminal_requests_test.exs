defmodule FermixCore.Management.SettingsTerminalRequestsTest do
  @moduledoc """
  The row of the coding section that turns the terminal requests of Claude Code on
  and off: what it says of each way the switch can stand, and what a save of it
  answers. A stand-in `claude` answers the switch that is saved to.
  """
  # async: false: the settings' home is an environment variable, a save puts
  # application environment, and the switch has one name.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Fermix.CLI.SettingsCommand
  alias FermixCore.Coding.Executor.ClaudeTerminalPlugin
  alias FermixCore.Coding.Executor.ClaudeTerminalSupervisor
  alias FermixCore.Coding.Executor.ClaudeTerminalSwitch
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Harness.Config
  alias FermixCore.Home.Archive.ConfigText
  alias FermixCore.Management.Router
  alias FermixCore.Management.Settings
  alias FermixCore.Management.Settings.CodingMachine
  alias FermixCore.Management.Settings.TerminalRequests, as: Row
  alias FermixCore.Setup.MachineFile
  alias FermixCore.Setup.RestartState
  alias FermixTestSupport.ClaudePluginCli
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.SecretWriterStub

  @section "harness_machine"
  @key "claude_terminal_requests"
  @label "Show Claude Code's terminal requests in Fermix"
  # The bound on one answer of the switch, and on a whole change, on a busy runner.
  @answer_ms 10_000
  @saved_ms 30_000
  @off %{on?: false, state: :off, failed: nil}
  @host [macos?: true, computer?: false]
  @about "When Claude Code asks for approval in a terminal on this Mac, your Fermix apps " <>
           "show the request too, and you can answer it there. Fermix installs a plugin " <>
           "in Claude Code for this."

  setup {FermixTestSupport.AppSettings, :restore_on_exit}

  describe "what the row says" do
    test "is off where it is off, and what it does" do
      assert {:ok, %{"rows" => [approval, row]}} = get(terminal_requests: @off)
      assert approval["key"] == "harness_approved"

      assert %{
               "key" => @key,
               "kind" => "toggle",
               "label" => @label,
               "footer" => @about,
               "value" => false,
               "read_only" => false,
               "restart" => false
             } = row

      assert row["info"] ==
               @about <>
                 " The terminal still asks as before, and the first answer counts. " <>
                 "Turning this off removes the plugin. Codex in a terminal is not covered."

      # A client that knows Code is shown the same row.
      assert {:ok, %{"rows" => [_chat, ^row]}} = get(terminal_requests: @off, coding_v: 1)
    end

    test "is on, with nothing to say, where it works" do
      row = row(%{@off | on?: true, state: :on})
      assert %{"value" => true, "footer" => @about} = row
    end

    # As an engine that starts is drawn while its first look runs.
    test "is on where that is stored and nothing is known of it yet" do
      row = row(%{@off | on?: true, state: {:busy, :checking}})
      assert %{"value" => true, "footer" => @about} = row
    end

    test "is where a change that still runs is going" do
      going = row(%{@off | on?: true, state: {:busy, :turning_on}})
      assert going["value"]
      assert going["footer"] == "Fermix is turning this on. It can take a few minutes."
      going = row(%{@off | state: {:busy, :turning_off}})
      refute going["value"]
      assert going["footer"] == "Fermix is turning this off. It can take a few minutes."
    end

    # On by default, it is on from the start and says what it waits for, but for a
    # home that is not set up yet, which has nothing to do about it.
    test "is on where it waits for Claude Code, and says so" do
      row = row(%{@off | on?: true, state: {:waiting, :cli_unavailable}})

      assert %{
               "value" => true,
               "footer" =>
                 "Claude Code is not installed on this Mac, or Fermix cannot find it. " <>
                   "This works once Fermix finds it."
             } = row

      row = row(%{@off | on?: true, state: {:waiting, :not_set_up}})
      assert %{"value" => true, "footer" => @about} = row
    end

    test "says why it is off by itself, and that the plugin was left" do
      for {note, sentence} <- [
            {{:taken, :elsewhere},
             "This is off because another Fermix home on this Mac has the plugin. " <>
               "Turn this on to take it over."},
            {{:given_up, {:curl_failed, "/usr/bin/curl", :eacces}},
             "This could not be turned on. The program curl does not run on this Mac, and the " <>
               "plugin needs it."},
            {{:gone, :disabled},
             "This went off because the plugin was turned off in Claude Code. " <>
               "Turn this on to use it again."},
            {{:gone, :absent},
             "This went off because the plugin was removed from Claude Code. " <>
               "Turn this on to install it again."},
            {{:gone, :elsewhere},
             "This went off because another Fermix home on this Mac took the plugin over. " <>
               "Turn this on to take it back."},
            {{:left, {:command_failed, %{words: "Try again later."}}},
             "This is off, but the plugin is still in Claude Code, where it does nothing. " <>
               "Turning this on and off again tries to remove it. " <>
               "Claude Code said: Try again later."},
            {{:left, {:timed_out, "claude plugin list"}},
             "This is off, but the plugin is still in Claude Code, where it does nothing. " <>
               "Turning this on and off again tries to remove it."}
          ] do
        assert %{"value" => false, "footer" => ^sentence} = row(%{@off | state: {:off, note}})
      end
    end

    test "gives each reason it was not turned on a sentence of its own" do
      for {reason, why} <- reasons() do
        assert %{"value" => false, "footer" => footer} =
                 row(%{@off | failed: {:turn_on, reason}})

        assert footer == "This could not be turned on. " <> why
        on = row(%{@off | on?: true, state: {:not_working, reason}})
        assert %{"value" => true, "footer" => footer} = on
        assert footer == "This is on but does not work. " <> why
      end

      # Turning it off changes nothing where the settings may not be written.
      failed = {:turn_off, {:not_saved, {:external_change, ["computer_use"]}}}

      assert %{"value" => true, "footer" => footer} =
               row(%{on?: true, state: :on, failed: failed})

      assert footer ==
               "This could not be turned off. The settings file changed outside Fermix. " <>
                 "Reload the settings first."
    end

    # Whether it is on is then not known, so nothing is said of that.
    test "says that the settings file cannot be read, and that nothing answers" do
      unread = {:not_working, {:not_read, {:config, "/invented/machine.toml", :eacces}}}
      why = "Fermix cannot read or understand machine.toml, its settings file for this Mac."

      for on? <- [true, false],
          do: assert(row(%{@off | on?: on?, state: unread})["footer"] == why)

      for unanswered <- [:not_running, :timed_out, {:stopped, :shutdown}] do
        assert %{"value" => false, "footer" => footer} = row({:error, unanswered})
        assert footer == "Fermix could not check this just now. Try again in a moment."
      end
    end

    test "names the package on Linux, and the machine it is about" do
      linux = [macos?: false, computer?: false, server_primary?: false]

      for {reason, why} <- [
            {{:curl_unavailable, "/usr/bin/curl"},
             "The program curl is missing on this computer, and the plugin needs it. " <>
               "Install the package curl, then turn this on."},
            {{:curl_without_unix_sockets, "/usr/bin/curl"},
             "The program curl on this computer cannot call a socket file, which the plugin " <>
               "needs. Install your system's own package curl, then turn this on."}
          ] do
        shown = %{@off | failed: {:turn_on, reason}}

        assert {:ok, %{"rows" => [_approval, row]}} =
                 Settings.get(@section, [terminal_requests: shown] ++ linux)

        assert row["footer"] == "This could not be turned on. " <> why
      end

      server = [macos?: false, computer?: false, server_primary?: true, terminal_requests: @off]
      assert {:ok, %{"rows" => [_approval, row]}} = Settings.get(@section, server)
      assert row["footer"] =~ "in a terminal on this server"
    end

    # What the command cuts off is read nowhere there. Claude Code's own words are as
    # long as they are, and come last.
    test "is all of it printed by `fermix settings`, but for the end of Claude Code's words" do
      for host <- hosts(),
          actor <- [[], [actor: {:desktop, "dev-1"}]],
          {shown, words} <- every_state() do
        opts = [computer?: false, terminal_requests: shown] ++ host ++ actor
        {:ok, %{"rows" => [_approval, %{"footer" => footer}]}} = route("settings.get", %{}, opts)
        {0, printed} = settings_command(["show", @section], opts)

        case words do
          nil ->
            assert String.contains?(printed, footer <> "\n"), footer

          words ->
            [ours, ""] = String.split(footer, words)
            assert String.ends_with?(ours, " Claude Code said: ")
            assert String.contains?(printed, ours <> String.first(words)), footer
        end
      end
    end
  end

  # `CopyTest` holds those to its rules.
  test "the row says nothing that the copy rules are not asked of" do
    where = for machine <- ["Mac", "computer", "server"], do: Row.where_sentence(machine)
    ruled = Enum.sort_by(CodingMachine.sentences() ++ where, &String.length/1, :desc)

    for host <- hosts(),
        actor <- [[], [actor: {:desktop, "dev-1"}]],
        {shown, words} <- every_state() do
      opts = [computer?: false, terminal_requests: shown] ++ host ++ actor
      {:ok, %{"rows" => [_approval, %{"footer" => footer}]}} = route("settings.get", %{}, opts)
      said = if words, do: String.replace_suffix(footer, words, ""), else: footer
      assert ruled |> Enum.reduce(said, &String.replace(&2, &1, "")) |> String.trim() == "", said
    end
  end

  defp hosts do
    [
      [macos?: true],
      [macos?: false, server_primary?: false],
      [macos?: false, server_primary?: true]
    ]
  end

  # Every way the switch can say it stands, with the words of Claude Code's in it.
  defp every_state do
    long = String.duplicate("The marketplace answered nothing at all. ", 8)
    unread = {:not_read, {:config, "/invented/machine.toml", :eacces}}
    refused = {:not_saved, {:external_change, ["computer_use"]}}

    whys =
      for {reason, _why} <- reasons() ++ [{unread, nil}, {refused, nil}] do
        case reason do
          {kind, %{words: <<_, _::binary>>} = said} -> {{kind, %{said | words: long}}, long}
          reason -> {reason, nil}
        end
      end

    left =
      for {why, words} <- whys, do: {%{@off | state: {:off, {:left, why}}}, words(why, words)}

    given_up =
      for {why, words} <- whys, do: {%{@off | state: {:off, {:given_up, why}}}, words}

    plain = for state <- plain_states(), do: {%{@off | state: state}, nil}

    failing =
      for {why, words} <- whys,
          shown <- [
            %{@off | on?: true, state: {:not_working, why}},
            %{@off | state: {:not_working, why}},
            %{@off | failed: {:turn_on, why}},
            %{@off | on?: true, state: :on, failed: {:turn_off, why}}
          ],
          do: {shown, words}

    [{{:error, :not_running}, nil}] ++ plain ++ left ++ given_up ++ failing
  end

  defp plain_states do
    gone = for how <- [:disabled, :absent, :elsewhere], do: {:off, {:gone, how}}
    waits = for what <- [:not_set_up, :cli_unavailable], do: {:waiting, what}
    busy = for doing <- [:turning_on, :turning_off, :checking], do: {:busy, doing}
    [:off, :on, {:off, {:taken, :elsewhere}}] ++ gone ++ waits ++ busy
  end

  # Of a plugin that stays only what a command of Claude Code's said is told.
  defp words({:command_failed, _said}, words), do: words
  defp words(_why, _words), do: nil

  # Every reason the switch gives, and its sentence on a Mac.
  defp reasons do
    curl = "/usr/bin/curl"
    log = "Fermix's log says why."
    failed = "Claude Code's plugin command does not work on this Mac."

    [
      {:cli_unavailable, "Claude Code is not installed on this Mac, or Fermix cannot find it."},
      {{:command_failed, %{command: "claude plugin install", code: nil, words: nil}}, failed},
      {{:command_failed, %{command: "claude plugin install", code: "blocked", words: "No."}},
       failed <> " Claude Code said: No."},
      {{:timed_out, "claude plugin list"}, failed},
      {{:unreadable_answer, "claude plugin list"}, failed},
      {{:curl_unavailable, curl},
       "The program curl is missing on this Mac, and the plugin needs it."},
      {{:curl_failed, curl, {:exit, 2}},
       "The program curl does not run on this Mac, and the plugin needs it."},
      {{:curl_without_unix_sockets, curl},
       "The program curl on this Mac cannot call a socket file, which the plugin needs."},
      {{:path_too_long, 120, 103}, too_long()},
      {{:door, {:path_too_long, 120, 103}}, too_long()},
      {{:unquotable_path, "/invented/it's here"},
       "The path of Fermix's home folder on this Mac has a character the plugin cannot use."},
      {{:door, {:mkdir, :eacces}},
       "Fermix cannot open the socket file that the plugin calls on this Mac. " <> log},
      {{:plugin, %{standing: :unloadable, version: nil, folder: nil, words: "Not found."}},
       "The plugin does not work in Claude Code on this Mac. Claude Code said: Not found."},
      {{:plugin, %{standing: :absent, version: nil, folder: nil, words: nil}},
       "The plugin does not work in Claude Code on this Mac."},
      {{:file, "/invented/ask", :enospc},
       "Fermix could not write the plugin's files on this Mac. " <> log},
      {{:not_saved, :enospc}, "Fermix could not save its settings file on this Mac. " <> log},
      {:timed_out, "It took too long, so Fermix stopped it."},
      {{:stopped, :killed}, "It stopped before it was done. " <> log},
      {{:launch, :eacces}, "Something went wrong on this Mac. " <> log}
    ]
  end

  defp too_long,
    do: "The path of Fermix's home folder on this Mac is too long for a socket file."

  # M61 D10: the switch is set on the computer whose Claude Code it changes.
  describe "an app on a linked computer" do
    test "is shown the home's row, and where to change it" do
      for {host, where} <- Enum.zip(hosts(), wheres()) do
        opts = [computer?: false, actor: {:desktop, "dev-1"}] ++ host
        opts = [terminal_requests: %{@off | on?: true, state: :on}] ++ opts

        assert {:ok, %{"rows" => [approval, row]}} = route("settings.get", %{}, opts)
        refute approval["read_only"]
        assert %{"read_only" => true, "value" => true, "footer" => ^where} = row
        assert row["info"] =~ "in a terminal on that "
      end
    end

    # What to do about it is for the computer it is done on, and Claude Code's words
    # come last, as they are what may be cut off.
    test "is told why it went off or does not work, and not what to do there" do
      [mac, linux | _server] = wheres()

      for {shown, footer} <- [
            {%{@off | state: {:off, {:gone, :disabled}}},
             "This went off because the plugin was turned off in Claude Code. " <> mac},
            {%{@off | failed: {:turn_on, {:door, {:mkdir, :eacces}}}},
             "This could not be turned on. Fermix cannot open the socket file that the plugin " <>
               "calls on that Mac. " <> mac},
            {%{
               @off
               | on?: true,
                 state: {:not_working, {:command_failed, %{command: "list", words: "No."}}}
             },
             "This is on but does not work. Claude Code's plugin command does not work on " <>
               "that Mac. " <> mac <> " Claude Code said: No."}
          ] do
        opts = [terminal_requests: shown, actor: {:desktop, "dev-1"}] ++ @host
        assert {:ok, %{"rows" => [_approval, row]}} = route("settings.get", %{}, opts)
        assert row["footer"] == footer
      end

      missing = %{@off | failed: {:turn_on, {:curl_unavailable, "/usr/bin/curl"}}}
      opts = [terminal_requests: missing, actor: {:desktop, "dev-1"}, computer?: false]
      host = [macos?: false, server_primary?: false]
      assert {:ok, %{"rows" => [_approval, row]}} = route("settings.get", %{}, opts ++ host)

      assert row["footer"] ==
               "This could not be turned on. The program curl is missing on that computer, " <>
                 "and the plugin needs it. " <> linux
    end
  end

  # Where the row is changed: on the Mac, the computer and the server of `hosts/0`.
  defp wheres do
    [
      "Change this on that Mac, in its Fermix app or setup page.",
      "Change this on that computer, in its Fermix app, setup page or `fermix settings`.",
      "Change this on that server, on its setup page or with `fermix settings`."
    ]
  end

  describe "a save" do
    setup do
      %{worker: start_supervised!({WorkerManager, name: nil})}
    end

    setup [:home, :claude]

    test "turns it on and off, and the row and the file follow", ctx do
      start(ctx)
      assert %{"value" => false, "footer" => @about} = drawn()
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      assert {:ok, %{"applied" => [@key]} = saved} = save(true)
      assert saved["side_effects"] == []
      # Other settings may need one: an earlier test can have left them changed.
      refute "harness" in for(reason <- saved["restart"]["reasons"], do: reason["section"])
      assert stored(ctx) == {:ok, "true"}
      assert %{"value" => true, "footer" => @about} = drawn()
      assert {:ok, %{"applied" => [@key], "side_effects" => []}} = save(false)
      assert stored(ctx) == {:ok, "false"}
      assert %{"value" => false, "footer" => @about} = drawn()
    end

    # A home whose settings are from before the switch, and an engine that starts on it.
    test "is what it takes: a home from an update has it off, and no draw writes", ctx do
      machine = MachineFile.path(ctx.home)
      before = "[fermix_core.harness]\napproved = true\n"
      File.write!(machine, before)
      start(ctx)
      assert %{"value" => false, "footer" => @about} = drawn()
      assert ClaudeTerminalSwitch.refresh() == :off
      assert %{"value" => false, "footer" => @about} = drawn()
      assert File.read!(machine) == before
      assert ClaudePluginCli.calls(ctx.user) == []
    end

    test "that finds no Claude Code says so under the row, and changes nothing", ctx do
      File.rename!(ctx.claude, ctx.claude <> "-away")
      start(ctx)
      log = capture_log(fn -> send(self(), save(true)) end)
      assert_receive {:error, {:invalid_params, @key, sentence}}
      assert sentence == "Claude Code is not installed on this Mac, or Fermix cannot find it."
      assert log =~ ":cli_unavailable"
      assert %{"value" => false, "footer" => footer} = drawn()
      assert footer == "This could not be turned on. " <> sentence
      assert stored(ctx) == :absent
    end

    # Its save is this engine's own, whoever sends it.
    test "from a linked computer's app cannot change it, and changes the approval beside it",
         ctx do
      clock = :counters.new(1, [])
      start(ctx, now: fn -> :counters.get(clock, 1) end)
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      assert {:ok, _saved} = save(true)
      :counters.add(clock, 1, 60_000)
      linked = [actor: {:desktop, "dev-1"}, computer_lookup: fn "dev-1" -> :unknown end]
      opts = [record_change: record_to(self())] ++ linked ++ @host

      for values <- [
            %{@key => false},
            %{@key => false, "harness_approved" => false},
            %{"harness_approved" => false, @key => true}
          ],
          coding <- [%{}, %{"coding_v" => 1}] do
        params = Map.put(coding, "values", values)
        assert {:error, :invalid_params, refused} = route("settings.apply", params, opts)

        assert refused == %{
                 "field" => @key,
                 "sentence" => "This setting is shown here and changed elsewhere."
               }
      end

      assert Config.approved?()
      refute_received {:recorded, _change}

      params = %{"values" => %{"harness_approved" => false}}
      assert {:ok, %{"applied" => ["harness_approved"]}} = route("settings.apply", params, opts)
      refute Config.approved?()
      assert_received {:recorded, %{what: :harness_approved, value: false}}
      assert stored(ctx) == {:ok, "true"}
      # What it held before the write was read, and that is no draw.
      assert ClaudeTerminalSwitch.state() == :on
    end

    # An app waits ten seconds for any answer.
    test "of an app's is answered before the app stops waiting" do
      test = self()

      switch = fn turn, ms ->
        send(test, {:asked, turn, ms})
        {:error, :no_answer}
      end

      opts = [terminal_requests: @off, terminal_requests_switch: switch] ++ @host
      params = %{"values" => %{@key => true}}
      assert {:error, :invalid_params, refused} = route("settings.apply", params, opts)
      assert_received {:asked, :turn_on, ms}
      assert ms < 10_000

      # The change may go on, so nothing is said of it.
      assert refused == %{
               "field" => @key,
               "sentence" => "Fermix could not check this just now. Try again in a moment."
             }
    end

    # The save's own limit, which the test's is too short for any change.
    test "that takes longer answers that it goes on, and a second one that it is busy", ctx do
      start(ctx, held(ctx))
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      assert {:ok, %{"applied" => [@key], "side_effects" => [going]}} = save(true, save_ms: 1)
      assert going == "Fermix is turning this on. It can take a few minutes."
      assert_receive {:asks, installing}, @answer_ms
      assert %{"value" => true, "footer" => ^going} = drawn()
      assert {:error, {:invalid_params, @key, busy}} = save(false)
      assert busy == "Fermix is still working on the last change here. Try again in a moment."
      refresh = joining()
      send(installing, :go_on)
      assert Task.await(refresh, @saved_ms) == :on
      assert %{"value" => true, "footer" => @about} = drawn()
    end

    test "that leaves the plugin in Claude Code is off, and says so", ctx do
      start(ctx)
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      assert {:ok, _saved} = save(true)
      ClaudePluginCli.answers(ctx.user, "marketplace-remove", 1, %{message: "Not today."})
      assert {:ok, %{"side_effects" => [left]}} = save(false)
      assert left =~ "This is off, but the plugin is still in Claude Code"
      assert left =~ "Claude Code said: Not today."
      assert %{"value" => false, "footer" => ^left} = drawn()
      assert stored(ctx) == {:ok, "false"}
    end

    test "over an edit made outside Fermix is refused as every save is", ctx do
      settings = :"terminal_requests_settings_#{System.unique_integer([:positive])}"
      machine = MachineFile.path(ctx.home)
      File.write!(machine, "[fermix_core.harness]\napproved = false\n")
      start_supervised!({RestartState, name: settings})
      start(ctx, restart_state: settings)
      edited = File.read!(machine) <> "\n[fermix_core.computer_use]\nbackground = true\n"
      File.write!(machine, edited)
      log = capture_log(fn -> send(self(), save(true)) end)
      assert_receive {:error, {:external_change, [@section]}}
      assert log =~ "external_change"
      assert File.read!(machine) == edited
    end

    # As the engine reads the file before it changes anything, whichever way it goes.
    test "over a settings file that cannot be read is refused as every save is", ctx do
      settings = :"terminal_requests_settings_#{System.unique_integer([:positive])}"
      machine = MachineFile.path(ctx.home)
      File.write!(machine, "[fermix_core.harness]\napproved = false\n")
      start_supervised!({RestartState, name: settings})
      start(ctx, restart_state: settings)
      File.write!(machine, "fermix_core = 5\n")

      for on? <- [true, false] do
        capture_log(fn -> send(self(), save(on?)) end)
        assert_receive {:error, {:config_unreadable, sentence}}
        assert is_binary(sentence)
      end

      assert File.read!(machine) == "fermix_core = 5\n"
    end

    # The command reads the section before it saves, and that read starts a look.
    test "by `fermix settings` follows the look that its own read started", ctx do
      clock = :counters.new(1, [])
      start(ctx, now: fn -> :counters.get(clock, 1) end)
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      assert {0, saved} = settings_command(["set", @section, "#{@key}=true"], patient())
      assert saved =~ "Saved This Mac (#{@section}): #{@key}"
      assert {0, shown} = settings_command(["show", @section])
      assert shown =~ "#{@label}: true  [toggle]\n"
      assert shown =~ @about
      :counters.add(clock, 1, 60_000)
      assert {0, _saved} = settings_command(["set", @section, "#{@key}=false"], patient())
      assert stored(ctx) == {:ok, "false"}
      File.rename!(ctx.claude, ctx.claude <> "-away")

      log =
        capture_log(fn ->
          send(self(), settings_command(["set", @section, "#{@key}=true"], patient()))
        end)

      assert_receive {1, said}
      assert said =~ "Claude Code is not installed on this Mac, or Fermix cannot find it."
      assert log =~ ":cli_unavailable"
    end

    # Two writers, so a save that named both could land half of itself.
    test "of both switches of the section changes neither", ctx do
      start(ctx)
      values = %{@key => true, "harness_approved" => false}

      assert Settings.apply(@section, values, @host) ==
               {:error,
                {:invalid_params, @section, "Change one of these two settings at a time."}}

      assert ClaudeTerminalSwitch.state() == :off
      assert stored(ctx) == :absent
      assert Config.approved?()
    end

    test "of the approval alone leaves it where it is", ctx do
      start(ctx)
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      assert {:ok, _saved} = save(true)

      assert {:ok, %{"applied" => ["harness_approved"]}} =
               Settings.apply(@section, %{"harness_approved" => false}, @host)

      refute Config.approved?()
      assert stored(ctx) == {:ok, "true"}
      assert ClaudeTerminalSwitch.state() == :on
    end

    # A draw starts a look of the switch's, and what only checks a value none.
    test "starts no look, and a draw does", ctx do
      clock = :counters.new(1, [])
      start(ctx, [now: fn -> :counters.get(clock, 1) end] ++ held(ctx))
      ClaudePluginCli.lists_after(ctx.user, "update", [ours(ctx)])
      assert {:ok, _going} = save(true, save_ms: 1)
      assert_receive {:asks, installing}, @answer_ms
      refresh = joining()
      send(installing, :go_on)
      assert Task.await(refresh, @saved_ms) == :on
      assert ClaudeTerminalSwitch.state() == :on
      :counters.add(clock, 1, 60_000)

      assert {:error, {:invalid_params, @key, "This setting takes true or false."}} =
               save("yes")

      assert %{} = Settings.secret_names(@host)
      assert ClaudeTerminalSwitch.state() == :on
      assert %{"value" => true} = drawn()
      assert ClaudeTerminalSwitch.state() == {:busy, :checking}
    end
  end

  defp record_to(test) do
    fn _home, change ->
      send(test, {:recorded, change})
      :ok
    end
  end

  defp get(opts), do: Settings.get(@section, opts ++ @host)

  defp row(shown) do
    {:ok, %{"rows" => [_approval, row]}} = get(terminal_requests: shown)
    row
  end

  defp drawn do
    {:ok, %{"rows" => [_approval, row]}} = get([])
    row
  end

  # Waits for the end of the change, but where a test names another limit.
  defp save(on?, opts \\ []) do
    opts = Keyword.put_new(opts, :save_ms, @saved_ms)
    Settings.apply(@section, %{@key => on?}, opts ++ @host)
  end

  # The same for a save by the router, which takes no such limit.
  defp patient do
    turn = fn turn, _ms -> ClaudeTerminalSwitch.turn_within(turn, @saved_ms) end
    [terminal_requests_switch: turn] ++ @host
  end

  # A `refresh` that the switch has heard of while something runs, so that it waits
  # for that and starts no look of its own.
  defp joining do
    switch = Process.whereis(ClaudeTerminalSwitch)
    1 = :erlang.trace(switch, true, [:receive])
    refresh = Task.async(&ClaudeTerminalSwitch.refresh/0)
    assert_receive {:trace, ^switch, :receive, {:"$gen_call", _from, :look}}, @answer_ms
    1 = :erlang.trace(switch, false, [:receive])
    refresh
  end

  # The command, whose requests this engine's router answers.
  defp settings_command(argv, answered \\ @host) do
    {:ok, out} = StringIO.open("")

    client = fn method, params, _opts ->
      with {:error, code, details} <- route(method, params, answered),
           do: {:error, {:management_error, Atom.to_string(code), "", details}}
    end

    opts = [client: client, stdout: out, stderr: out, app_managed?: fn -> false end]
    status = SettingsCommand.run(argv, [restart_route: fn -> :foreground end] ++ opts)
    {_in, said} = StringIO.contents(out)
    {status, said}
  end

  defp route(method, params, opts) do
    request = %{
      request_id: "req-1",
      protocol_version: 2,
      method: method,
      params: Map.put(params, "section", @section)
    }

    Router.route(request, opts)
  end

  # A Fermix home short enough for a socket's path, and the settings of its own.
  defp home(_ctx) do
    previous = System.get_env("FERMIX_HOME")
    home = Path.join(System.tmp_dir!(), "tr-#{System.unique_integer([:positive, :monotonic])}")
    SafeRm.mark!(home)
    File.mkdir_p!(home)
    System.put_env("FERMIX_HOME", home)
    SecretWriterStub.reset()
    Application.put_env(:fermix_core, :secret_writer, SecretWriterStub)
    # As the boot of a home without a settings file leaves it.
    Application.put_env(:fermix_core, :harness, Config.new_home())
    :ok = RestartState.record_persisted_baseline()

    on_exit(fn ->
      SecretWriterStub.reset()

      if previous,
        do: System.put_env("FERMIX_HOME", previous),
        else: System.delete_env("FERMIX_HOME")

      SafeRm.rm_rf!(home)
      :ok = RestartState.record_persisted_baseline()
    end)

    %{home: home}
  end

  defp claude(ctx) do
    user = SafeRm.make_tmp_dir!("settings-terminal-requests")
    on_exit(fn -> SafeRm.rm_rf!(user) end)
    claude = ClaudePluginCli.install!(user)
    ClaudePluginCli.answers(user, "list", 0, [])
    curl = Path.join(user, "curl")
    File.write!(curl, "#!/bin/sh\necho 'Features: UnixSockets'\n")
    File.chmod!(curl, 0o700)

    opts = [
      profile: "general",
      find_executable: fn "claude" -> if File.exists?(claude), do: claude end,
      curl: curl,
      worker: ctx.worker,
      home: user,
      user: "owner",
      path: "/bin:/usr/bin",
      claude_config_dir: Path.join(user, "claude-state")
    ]

    %{user: user, claude: claude, opts: opts}
  end

  defp start(ctx, opts \\ []),
    do: start_supervised!({ClaudeTerminalSupervisor, Keyword.merge(ctx.opts, opts)})

  # A `claude` the switch has once the test says so.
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

  defp stored(ctx) do
    machine = MachineFile.path(ctx.home)

    if File.exists?(machine),
      do: ConfigText.value(File.read!(machine), "fermix_core.harness", @key),
      else: :absent
  end
end
