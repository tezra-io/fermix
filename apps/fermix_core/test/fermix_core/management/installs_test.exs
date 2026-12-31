defmodule FermixCore.Management.InstallsTest do
  @moduledoc """
  The job-backed device operations: `capabilities.install.start`,
  `browser.install.start`, `computer_use.grant.start` and
  `meetings.signin.start`, plus the one read beside them,
  `computer_use.permissions.get`.

  Every installer, prompt and sign-in is injected, so nothing here downloads a
  binary, raises an OS dialog or launches a browser.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixCore.Browser.Error, as: BrowserError
  alias FermixCore.Management.Capabilities
  alias FermixCore.Management.ComputerUse
  alias FermixCore.Management.Jobs
  alias FermixCore.Management.Meetings
  alias FermixCore.Transcription.Local.SidecarInstaller, as: SttInstaller
  alias FermixTestSupport.ManagementJob

  setup context do
    tasks = :"install_tasks_#{:erlang.phash2(context.test)}"
    start_supervised!({Task.Supervisor, name: tasks}, id: tasks)

    server =
      start_supervised!(
        {Jobs, name: :"install_jobs_#{:erlang.phash2(context.test)}", task_supervisor: tasks}
      )

    %{jobs: [server: server]}
  end

  describe "capabilities.install.start" do
    test "the computer use helper install names its download phase", %{jobs: jobs} do
      owner = self()

      install = fn ->
        send(owner, {:installing, self()})

        receive do
          :finish -> {:ok, "/tmp/compux"}
        end
      end

      announce = fn ->
        send(owner, :announced)
        :ok
      end

      assert {:ok, started} =
               Capabilities.install_start("computer_use_sidecar",
                 jobs: jobs,
                 install: install,
                 announce: announce
               )

      assert started["kind"] == "capability_install"
      assert started["budget_ms"] == Jobs.budget_ms(:capability_install)

      assert_receive {:installing, pid}
      assert {:ok, running} = Jobs.get(started["job_id"], jobs)
      assert running["phase"] == "sidecar_downloading"
      refute_received :announced

      send(pid, :finish)
      assert {:ok, done} = terminal(jobs, started["job_id"])

      assert done["status"] == "completed"
      assert done["result"] == %{"target" => "computer_use_sidecar", "installed" => true}

      # Nothing restarts, so whoever reads what a helper offers is told here,
      # as after the boot's own fetch: a server uses all of it at once.
      assert_received :announced
    end

    # A meeting join needs the sidecar AND the browser it launches, so an
    # install that stops after the first would report a capability that cannot
    # run.
    test "the notetaker install runs both halves before reporting installed", %{jobs: jobs} do
      owner = self()

      install = fn ->
        send(owner, :sidecar)
        {:ok, "/tmp/fermix-meetbot"}
      end

      install_browser = fn ->
        send(owner, :browser)
        {:ok, :installed}
      end

      assert {:ok, started} =
               Capabilities.install_start("meetbot",
                 jobs: jobs,
                 always_on_server: false,
                 install: install,
                 install_browser: install_browser
               )

      assert {:ok, done} = terminal(jobs, started["job_id"])

      assert_receive :sidecar
      assert_receive :browser
      assert done["status"] == "completed"
      assert done["result"] == %{"target" => "meetbot", "installed" => true}
    end

    # M54 §10.2: turning iMessage on installs Fermix Messages through this
    # target, the compux card pattern.
    test "the iMessage helper installs as its own target", %{jobs: jobs} do
      install = fn -> {:ok, "/tmp/Fermix Messages.app/Contents/MacOS/fermix-messages"} end

      assert {:ok, started} =
               Capabilities.install_start("imessage_helper", jobs: jobs, install: install)

      assert {:ok, done} = terminal(jobs, started["job_id"])
      assert done["status"] == "completed"
      assert done["result"] == %{"target" => "imessage_helper", "installed" => true}
    end

    test "each iMessage helper refusal is named in the daemon's words", %{jobs: jobs} do
      cases = [
        {:pin_not_set, "pins no Fermix Messages release"},
        {{:helper_unverified, :team_id_mismatch}, "not signed by Fermix"},
        {{:helper_unverified, "a sealed resource is missing"}, "not signed by Fermix"},
        {{:unsupported_platform, :imessage}, "runs only on the Mac"},
        {{:lsregister_failed, 3, "failed"}, "could not be registered"}
      ]

      for {reason, sentence} <- cases do
        install = fn -> {:error, reason} end

        assert {:ok, started} =
                 Capabilities.install_start("imessage_helper", jobs: jobs, install: install)

        assert {:ok, %{"status" => "failed", "failure" => failure}} =
                 terminal(jobs, started["job_id"])

        assert failure["sentence"] =~ sentence
      end
    end

    test "an unpinned notetaker release refuses in the installer's own words", %{jobs: jobs} do
      install = fn -> {:error, :no_pinned_release} end

      assert {:ok, started} =
               Capabilities.install_start("meetbot",
                 jobs: jobs,
                 always_on_server: false,
                 install: install
               )

      assert {:ok, done} = terminal(jobs, started["job_id"])

      assert done["status"] == "failed"
      assert done["failure"]["sentence"] =~ "No meetbot sidecar release is pinned"
    end

    # M97 D24: on an Always On server the notetaker joins Zoom alone, which
    # needs no binary, and Google Meet is unavailable there, so its install
    # downloads nothing and says why, in the sentence every surface uses.
    test "the notetaker install on an Always On server says Google Meet is unavailable", %{
      jobs: jobs
    } do
      opts = [
        jobs: jobs,
        always_on_server: true,
        install: fn -> flunk("a server must not download the notetaker") end,
        install_browser: fn -> flunk("a server must not download its browser") end
      ]

      assert {:ok, started} = Capabilities.install_start("meetbot", opts)
      assert {:ok, done} = terminal(jobs, started["job_id"])

      assert done["status"] == "failed"
      assert done["failure"]["sentence"] == FermixCore.Meetings.meet_unavailable_sentence()
    end

    # The app's install row runs on every Mac, so a machine this build has no
    # sidecar for is answered in the words the rest of setup uses for it, and a
    # failed install chooses nothing.
    test "an on-device speech install on a machine with no build says so", %{jobs: jobs} do
      install = fn _opts -> {:error, :no_release_pinned} end
      choose = fn -> flunk("chose a backend that did not install") end

      assert {:ok, started} =
               Capabilities.install_start("local_stt",
                 jobs: jobs,
                 install: install,
                 choose_dictation: choose
               )

      assert {:ok, done} = terminal(jobs, started["job_id"])

      assert done["status"] == "failed"
      assert done["failure"]["sentence"] == SttInstaller.error_message(:no_release_pinned)
    end

    # A ring fills from the first byte: the whole is known before anything moves.
    test "the on-device speech install reports the bytes of all it downloads", %{jobs: jobs} do
      owner = self()

      install = fn opts ->
        progress = Keyword.fetch!(opts, :progress)
        progress.({:bytes, 0, 35_337_796})
        send(owner, {:started, self()})

        receive do
          :finish ->
            progress.({:bytes, 35_337_796, 35_337_796})
            :ok
        end
      end

      assert {:ok, started} =
               Capabilities.install_start("local_stt",
                 jobs: jobs,
                 install: install,
                 starts: fn -> :ok end,
                 choose_dictation: fn -> send(owner, :chosen) && :ok end
               )

      assert_receive {:started, pid}
      assert {:ok, running} = Jobs.get(started["job_id"], jobs)
      assert running["phase"] == "downloading"
      assert running["progress"] == %{"done" => 0, "total" => 35_337_796, "unit" => "bytes"}

      send(pid, :finish)
      assert {:ok, done} = terminal(jobs, started["job_id"])
      assert done["status"] == "completed"
      assert_received :chosen
    end

    # The download is in, so the job says so, and why dictation did not follow.
    test "an install whose dictation could not be set says both", %{jobs: jobs} do
      choose = fn -> {:error, {:unavailable, "Speech on your computer is installed, but no."}} end

      assert {:ok, started} =
               Capabilities.install_start("local_stt",
                 jobs: jobs,
                 install: fn _opts -> :ok end,
                 starts: fn -> :ok end,
                 choose_dictation: choose
               )

      assert {:ok, done} = terminal(jobs, started["job_id"])
      assert done["status"] == "failed"
      assert done["failure"]["sentence"] == "Speech on your computer is installed, but no."
    end

    # A download that cannot run on this computer must not take dictation from
    # a provider that works.
    test "an install whose speech does not start here sets nothing, and says why",
         %{jobs: jobs} do
      for {reason, sentence} <- [
            {{:sidecar_exit, 4},
             "Speech on your computer was downloaded, but this computer cannot lock it " <>
               "away from everything else: it needs Linux 5.13 or newer with Landlock " <>
               "turned on. Dictation was not changed."},
            {{:sidecar_exit, 3},
             "Speech on your computer was downloaded, but it did not start on this " <>
               "computer. Dictation was not changed."}
          ] do
        assert {:ok, started} =
                 Capabilities.install_start("local_stt",
                   jobs: jobs,
                   install: fn _opts -> :ok end,
                   starts: fn -> {:error, reason} end,
                   choose_dictation: fn -> flunk("chose speech that does not start") end
                 )

        {done, _log} = with_log(fn -> terminal(jobs, started["job_id"]) end)
        assert {:ok, %{"status" => "failed", "failure" => %{"sentence" => ^sentence}}} = done
      end
    end

    # Each of the installers' refusals has a sentence of its own, never the
    # residue's.
    test "an on-device speech install that fails a check says which", %{jobs: jobs} do
      for {reason, sentence} <- [
            {{:checksum_mismatch, "en-ru-uk.tzf.gz", "a", "b"},
             "The download did not match the checksum it was published with."},
            {{:size_mismatch, "en-ru-uk.tzf.gz", 10, 9},
             "The download was not the size it was published at, so it was not installed."},
            {{:download_status, 404, "https://stt.test/x"},
             "The download server answered 404, so nothing was installed."}
          ] do
        assert {:ok, started} =
                 Capabilities.install_start("local_stt",
                   jobs: jobs,
                   install: fn _opts -> {:error, reason} end,
                   choose_dictation: fn -> flunk("chose after a failed install") end
                 )

        assert {:ok, done} = terminal(jobs, started["job_id"])
        assert done["failure"]["sentence"] == sentence
      end
    end

    # A reason with no sentence of its own carries the operator's own paths, so
    # the published sentence is fixed and the term goes to the daemon log.
    test "an unnamed install failure publishes a fixed sentence", %{jobs: jobs} do
      install = fn -> {:error, {:cache_write_failed, "/Users/example/.fermix/plugins/compux"}} end

      assert {:ok, started} =
               Capabilities.install_start("computer_use_sidecar", jobs: jobs, install: install)

      assert {:ok, done} = terminal(jobs, started["job_id"])

      assert done["status"] == "failed"
      assert done["failure"]["sentence"] == "The install did not finish. See the daemon log."
    end

    test "a download that did not match its checksum says so", %{jobs: jobs} do
      install = fn -> {:error, {:checksum_mismatch, "abc", "def"}} end

      assert {:ok, started} =
               Capabilities.install_start("computer_use_sidecar", jobs: jobs, install: install)

      assert {:ok, done} = terminal(jobs, started["job_id"])

      assert done["failure"]["sentence"] ==
               "The download did not match the checksum it was published with."
    end

    test "an unknown target is refused by field and mints no job", %{jobs: jobs} do
      assert {:error, {:invalid_params, "target", _sentence}} =
               Capabilities.install_start("something_else", jobs: jobs)

      assert {:ok, []} = Jobs.list(jobs)
    end

    test "a second install of the same target is refused as busy", %{jobs: jobs} do
      owner = self()

      install = fn ->
        send(owner, :installing)

        receive do
          :finish -> {:ok, "/tmp/compux"}
        end
      end

      assert {:ok, _first} =
               Capabilities.install_start("computer_use_sidecar", jobs: jobs, install: install)

      assert_receive :installing

      assert {:error, {:busy, "capability_install"}} =
               Capabilities.install_start("computer_use_sidecar", jobs: jobs, install: install)
    end

    # Two rows start a capability_install (Voice's speech model, Meetings'
    # notetaker), and a linked computer's own helpers join them in job.list:
    # each job names its target from the start, so a row finds its own. Each
    # install here refuses at once, so nothing is downloaded.
    test "each install's job names its target, from its start on", %{jobs: jobs} do
      refuse = fn -> {:error, :no_pinned_release} end

      for target <- Capabilities.targets() do
        assert {:ok, %{"target" => ^target, "job_id" => job_id}} =
                 Capabilities.install_start(target,
                   jobs: jobs,
                   install: refuse,
                   offered?: false,
                   always_on_server: false
                 )

        assert {:ok, %{"status" => "failed", "target" => ^target}} = terminal(jobs, job_id)
      end

      assert {:ok, %{"target" => "browser", "job_id" => job_id}} =
               Capabilities.browser_install_start(
                 jobs: jobs,
                 install: fn -> {:error, :no_pinned_release} end
               )

      assert {:ok, %{"target" => "browser"}} = terminal(jobs, job_id)
    end

    test "the published target catalog is closed" do
      assert Capabilities.targets() == ~w(computer_use_sidecar meetbot local_stt imessage_helper)
    end
  end

  # The download is the notetaker's own install step, and it is judged by what
  # the launcher can start afterwards: the result names that browser.
  describe "browser.install.start" do
    @found {:ok, %{path: "/tmp/chrome", label: "Google Chrome for Testing"}}

    test "downloads the helper, then Chromium, and names the browser tasks now use", %{
      jobs: jobs
    } do
      owner = self()

      install = fn ->
        send(owner, {:sidecar, self()})

        receive do
          :finish -> {:ok, "/tmp/fermix-meetbot"}
        end
      end

      install_browser = fn ->
        send(owner, :browser)
        {:ok, :installed}
      end

      assert {:ok, started} =
               Capabilities.browser_install_start(
                 browser_opts(jobs, install: install, install_browser: install_browser)
               )

      assert started["kind"] == "browser_install"
      assert started["budget_ms"] == Jobs.budget_ms(:browser_install)

      assert_receive {:sidecar, pid}
      assert {:ok, running} = Jobs.get(started["job_id"], jobs)
      assert running["phase"] == "sidecar_downloading"

      send(pid, :finish)
      assert {:ok, done} = terminal(jobs, started["job_id"])

      assert_receive :browser
      assert done["status"] == "completed"
      assert done["result"] == %{"installed" => true, "browser" => "Google Chrome for Testing"}
    end

    # An installer that exits 0 is not a browser: the launcher has to find one,
    # or the pane would show a finished download beside "no browser".
    test "a download the launcher still cannot find fails rather than completing", %{
      jobs: jobs
    } do
      missing = fn ->
        {:error, BrowserError.new("chrome_missing", "Chrome executable was not found")}
      end

      assert {:ok, started} =
               Capabilities.browser_install_start(browser_opts(jobs, resolve: missing))

      assert {:ok, done} = terminal(jobs, started["job_id"])

      assert done["status"] == "failed"
      assert done["failure"]["code"] == "unavailable"

      assert done["failure"]["sentence"] ==
               "The download finished, but Fermix still finds no browser to run tasks in. " <>
                 "See the daemon log."
    end

    # A refused browser configuration is not cleared by a download, so the job
    # says what the launcher would say rather than that nothing was found.
    test "a refused browser configuration is answered in its own words", %{jobs: jobs} do
      refused = fn ->
        {:error, BrowserError.new("invalid_config", "max_tabs must be a positive integer")}
      end

      assert {:ok, started} =
               Capabilities.browser_install_start(browser_opts(jobs, resolve: refused))

      assert {:ok, done} = terminal(jobs, started["job_id"])

      assert done["status"] == "failed"
      assert done["failure"]["sentence"] == "max_tabs must be a positive integer"
    end

    test "a machine the notetaker has no build for has no Chromium download", %{jobs: jobs} do
      for reason <- [
            :no_pinned_release,
            {:unsupported_target, "windows-x86_64"},
            {:no_pinned_artifact, "v0.3.4", "macos-x86_64"}
          ] do
        install = fn -> {:error, reason} end

        assert {:ok, started} =
                 Capabilities.browser_install_start(browser_opts(jobs, install: install))

        assert {:ok, done} = terminal(jobs, started["job_id"])

        assert done["status"] == "failed"
        assert done["phase"] == "sidecar_downloading"
        assert done["failure"]["sentence"] == "Fermix has no Chromium download for this machine."
      end
    end

    test "a failed Chromium step fails in the browser's own words", %{jobs: jobs} do
      install_browser = fn -> {:error, {:browser_install_failed, 1}} end

      assert {:ok, started} =
               Capabilities.browser_install_start(
                 browser_opts(jobs, install_browser: install_browser)
               )

      assert {:ok, done} = terminal(jobs, started["job_id"])

      assert done["status"] == "failed"
      assert done["phase"] == "downloading"
      assert done["failure"]["sentence"] == "Chromium could not be installed."
    end

    test "a download that did not match its checksum says so", %{jobs: jobs} do
      install = fn -> {:error, {:checksum_mismatch, "a", "b"}} end

      assert {:ok, started} =
               Capabilities.browser_install_start(browser_opts(jobs, install: install))

      assert {:ok, done} = terminal(jobs, started["job_id"])

      assert done["failure"]["sentence"] ==
               "The download did not match the checksum it was published with."
    end

    test "a second download is refused as busy", %{jobs: jobs} do
      owner = self()

      install = fn ->
        send(owner, :installing)

        receive do
          :finish -> {:ok, "/tmp/fermix-meetbot"}
        end
      end

      assert {:ok, _first} =
               Capabilities.browser_install_start(browser_opts(jobs, install: install))

      assert_receive :installing

      assert {:error, {:busy, "browser_install"}} =
               Capabilities.browser_install_start(browser_opts(jobs, install: install))
    end
  end

  describe "computer_use.permissions.get" do
    test "a probed helper reports its grants and when they were read" do
      probe = fn ->
        {:ok, %{state: :probed, screen_capture: true, input_control: false, platform: "macos"}}
      end

      assert {:ok, view} = ComputerUse.permissions(probe: probe)

      assert view["installed"] == true
      assert view["screen_capture"] == true
      assert view["input_control"] == false
      assert {:ok, _at, 0} = DateTime.from_iso8601(view["probed_at"])
    end

    test "an absent helper reports nothing granted and nothing probed" do
      probe = fn -> {:ok, %{state: :not_installed}} end

      assert {:ok, view} = ComputerUse.permissions(probe: probe)

      assert view == %{
               "installed" => false,
               "screen_capture" => false,
               "input_control" => false,
               "probed_at" => nil
             }
    end

    # Switched off is not the same as absent: the pane needs to know which of
    # "install it" and "turn it on" to offer.
    test "a switched-off feature still reports whether the helper is on disk" do
      probe = fn -> {:ok, %{state: :disabled}} end

      assert {:ok, view} = ComputerUse.permissions(probe: probe, installed?: fn -> true end)
      assert view["installed"] == true
      assert view["probed_at"] == nil

      assert {:ok, absent} = ComputerUse.permissions(probe: probe, installed?: fn -> false end)
      assert absent["installed"] == false
    end

    test "a helper that cannot be asked answers unavailable, not a wrong grant state" do
      probe = fn -> {:error, :port_closed} end

      assert {:error, {:unavailable, "computer_use_permissions"}} =
               ComputerUse.permissions(probe: probe)
    end
  end

  describe "computer_use.grant.start" do
    test "the grant is a job whose result is what the OS actually granted", %{jobs: jobs} do
      grant = fn -> {:ok, %{screen_capture: true, input_control: false}} end

      assert {:ok, started} = ComputerUse.grant_start(jobs: jobs, grant: grant)
      assert started["kind"] == "computer_use_grant"
      assert started["budget_ms"] == Jobs.budget_ms(:computer_use_grant)

      assert {:ok, done} = terminal(jobs, started["job_id"])
      assert done["status"] == "completed"
      assert done["result"] == %{"screen_capture" => true, "input_control" => false}
    end

    test "a grant that cannot be raised fails with the daemon's sentence", %{jobs: jobs} do
      grant = fn -> {:error, :not_installed} end

      assert {:ok, started} = ComputerUse.grant_start(jobs: jobs, grant: grant)
      assert {:ok, done} = terminal(jobs, started["job_id"])

      assert done["status"] == "failed"
      assert done["failure"]["sentence"] == "Fermix Computer Use is not installed yet."
    end

    test "a grant refused for an unnamed reason publishes a fixed sentence", %{jobs: jobs} do
      grant = fn -> {:error, {:driver_crashed, "/Applications/Fermix.app"}} end

      assert {:ok, started} = ComputerUse.grant_start(jobs: jobs, grant: grant)
      assert {:ok, done} = terminal(jobs, started["job_id"])

      assert done["failure"]["sentence"] ==
               "The permission prompts could not be raised. See the daemon log."
    end
  end

  describe "meetings.signin.start" do
    test "the sign-in is a job that waits on a person", %{jobs: jobs} do
      owner = self()

      signin = fn ->
        send(owner, {:signing_in, self()})

        receive do
          :finish -> {:ok, :signed_in}
        end
      end

      assert {:ok, started} = Meetings.signin_start(signin_opts(jobs, signin))
      assert started["kind"] == "meetings_signin"
      assert started["budget_ms"] == Jobs.budget_ms(:meetings_signin)

      assert_receive {:signing_in, pid}
      assert {:ok, running} = Jobs.get(started["job_id"], jobs)
      assert running["phase"] == "awaiting_signin"

      send(pid, :finish)
      assert {:ok, done} = terminal(jobs, started["job_id"])
      assert done["result"] == %{"signed_in" => true}
    end

    # The refusal is the whole of the answer, so it reaches the operator as the
    # job's own sentence rather than as a bare capability name.
    test "a missing notetaker refuses inside the job, with the reason", %{jobs: jobs} do
      opts =
        jobs
        |> signin_opts(fn -> flunk("the sign-in must not launch without the notetaker") end)
        |> Keyword.put(:installed?, fn -> false end)

      assert {:ok, started} = Meetings.signin_start(opts)
      assert {:ok, done} = terminal(jobs, started["job_id"])

      assert done["status"] == "failed"

      assert done["failure"]["sentence"] ==
               "Install the meeting notetaker first; the sign-in needs it."
    end

    test "a missing notetaker browser refuses with its own reason", %{jobs: jobs} do
      opts =
        jobs
        |> signin_opts(fn -> flunk("the sign-in must not launch without the browser") end)
        |> Keyword.put(:browser_installed?, fn -> false end)

      assert {:ok, started} = Meetings.signin_start(opts)
      assert {:ok, done} = terminal(jobs, started["job_id"])

      assert done["failure"]["sentence"] =~ "browser is not installed yet"
    end

    # M97 D24: the sign-in opens a window, and an Always On server has no
    # screen, so after a move it refuses before it launches anything.
    test "a sign-in on an Always On server says Google Meet is unavailable", %{jobs: jobs} do
      opts =
        jobs
        |> signin_opts(fn -> flunk("a server must not open a sign-in window") end)
        |> Keyword.put(:always_on_server, true)

      assert {:ok, started} = Meetings.signin_start(opts)
      assert {:ok, done} = terminal(jobs, started["job_id"])

      assert done["status"] == "failed"
      assert done["failure"]["sentence"] == FermixCore.Meetings.meet_unavailable_sentence()
    end

    test "a cancelled sign-in says so rather than reporting a bare exit", %{jobs: jobs} do
      assert {:ok, started} =
               Meetings.signin_start(signin_opts(jobs, fn -> {:error, :cancelled} end))

      assert {:ok, done} = terminal(jobs, started["job_id"])

      assert done["failure"]["sentence"] == "The sign-in window was closed before it finished."
    end

    test "a sign-in window that would not open says so", %{jobs: jobs} do
      failed = fn -> {:error, {:spawn_failed, "/Users/example/.fermix/plugins/meetbot/bin"}} end

      assert {:ok, started} = Meetings.signin_start(signin_opts(jobs, failed))
      assert {:ok, done} = terminal(jobs, started["job_id"])

      assert done["failure"]["sentence"] == "The sign-in window could not be opened."
    end

    # A reason with no sentence of its own names files on the operator's disk,
    # so it goes to the daemon log and the published sentence stays fixed.
    test "a sign-in refused for an unnamed reason publishes a fixed sentence", %{jobs: jobs} do
      failed = fn -> {:error, {:profile_locked, "/Users/example/.fermix/plugins/meetbot"}} end

      assert {:ok, started} = Meetings.signin_start(signin_opts(jobs, failed))
      assert {:ok, done} = terminal(jobs, started["job_id"])

      assert done["failure"]["sentence"] == "The sign-in did not finish. See the daemon log."
    end

    test "a second sign-in is refused as busy", %{jobs: jobs} do
      owner = self()

      signin = fn ->
        send(owner, :signing_in)

        receive do
          :finish -> {:ok, :signed_in}
        end
      end

      assert {:ok, _first} = Meetings.signin_start(signin_opts(jobs, signin))
      assert_receive :signing_in

      assert {:error, {:busy, "meetings_signin"}} =
               Meetings.signin_start(signin_opts(jobs, signin))
    end
  end

  # Every download and the launcher's answer injected: nothing here fetches a
  # helper or a browser, and the host's own Chrome never decides a verdict.
  defp browser_opts(jobs, overrides) do
    Keyword.merge(
      [
        jobs: jobs,
        install: fn -> {:ok, "/tmp/fermix-meetbot"} end,
        install_browser: fn -> {:ok, :already} end,
        resolve: fn -> @found end
      ],
      overrides
    )
  end

  defp signin_opts(jobs, signin) do
    [
      jobs: jobs,
      signin: signin,
      installed?: fn -> true end,
      browser_installed?: fn -> true end,
      always_on_server: false
    ]
  end

  defp terminal(jobs, job_id), do: {:ok, ManagementJob.ended!(job_id, jobs)}
end
