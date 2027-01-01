defmodule FermixCore.Management.HarnessUpdateTest do
  @moduledoc """
  `coding_agents.update`: the owner's press of Update on a harness's row. One fake program
  (`test/support/updating_cli.sh`) stands for every harness's. What it says is of the shape
  the real update commands print, with every value made up.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FermixCore.Capabilities.BuiltinSeeder
  alias FermixCore.Coding.Executor.Native
  alias FermixCore.Coding.Executor.WorkerManager
  alias FermixCore.Coding.Harness
  alias FermixCore.Management.Jobs
  alias FermixCore.Management.Router
  alias FermixTestSupport.ChalkHarness
  alias FermixTestSupport.ManagementJob
  alias FermixTestSupport.PaperHarness
  alias FermixTestSupport.PencilHarness
  alias FermixTestSupport.SafeRm
  alias FermixTestSupport.TestSourceScan
  alias FermixTestSupport.WireSchema

  @program Path.expand("../../../../../test/support/updating_cli.sh", __DIR__)
  @shipped [Harness.Codex, Harness.Claude, Harness.Antigravity]
  # A program is started, stopped or killed at the pace of the computer.
  @wait_ms 10_000

  # It says it is up on `up`, which it and the command it runs keep open: the test's end of
  # it closes once both are gone. Neither ends when it is asked to.
  @stays """
  exec 3>"$HOME/up"
  set -m
  /bin/sh -c 'trap "" TERM; while :; do sleep 1; done' &
  trap '' TERM
  echo up >&3
  while :; do sleep 1; done
  """

  setup_all do: %{worker: start_supervised!({WorkerManager, name: nil})}

  setup ctx do
    home = SafeRm.make_tmp_dir!("harness-update")
    on_exit(fn -> SafeRm.rm_rf!(home) end)

    tasks = :"harness_update_tasks_#{:erlang.phash2(ctx.test)}"
    start_supervised!({Task.Supervisor, name: tasks}, id: tasks)
    name = :"harness_update_jobs_#{:erlang.phash2(ctx.test)}"
    jobs = [server: start_supervised!({Jobs, name: name, task_supervisor: tasks})]

    coding = [
      worker: ctx.worker,
      executor_id: "greenhouse",
      total_memory_bytes: 8_589_934_592,
      home: home,
      user: "gardener",
      path: "/bin:/usr/bin",
      find_executable: fn _name -> @program end
    ]

    opts = [
      harnesses: @shipped ++ [PaperHarness, PencilHarness],
      jobs: jobs,
      coding: coding,
      sign_in: [path: Path.join(home, "no-marks.db")],
      probes: [
        harness_vendors: fn -> detected(true) end,
        machine: fn -> "this computer" end,
        engine_role: fn -> :primary end
      ]
    ]

    write(home, version: "paper 3.1.4", who: "")
    %{home: home, jobs: jobs, coding: coding, opts: opts}
  end

  defp detected(installed) do
    for name <- ~w(claude codex antigravity paper pencil), into: %{} do
      {name, %{vendor: name, available?: installed, version: "9.9.9", auth: :unverified}}
    end
  end

  defp write(home, files) do
    for {name, text} <- files,
        do: File.write!(Path.join(home, Atom.to_string(name)), text <> "\n")
  end

  defp read(home, name), do: home |> Path.join(name) |> File.read!() |> String.trim()

  defp press(vendor, opts, params \\ %{}) do
    params =
      Map.merge(%{"vendor" => vendor, "coding_v" => 1, "executor_id" => "greenhouse"}, params)

    request = %{request_id: "r", protocol_version: 2, method: "coding_agents.update"}
    Router.route(Map.put(request, :params, params), operation_opts: opts)
  end

  defp pressed!(vendor, ctx, opts \\ nil) do
    assert {:ok, view} = press(vendor, opts || ctx.opts)
    view
  end

  defp ended!(view, ctx), do: ManagementJob.ended!(view["job_id"], ctx.jobs)

  # What a check of the account says, where a test is not about the check.
  defp checked(ctx, version) do
    check = fn vendor, _opts ->
      %{vendor: vendor, state: :ready, ready: true, recovery: :host, version: version}
      |> Map.merge(%{billing: :subscription, checked_at: 1_767_139_200})
    end

    Keyword.update!(ctx.opts, :coding, &Keyword.put(&1, :check, check))
  end

  # The test's end of `up`: it is told what is written there, and that nobody holds it.
  # A test that fails before anybody holds it would leave the reader waiting for good, so
  # the end of every test opens it once for the reader.
  defp up!(home) do
    fifo = Path.join(home, "up")
    {_out, 0} = System.cmd("mkfifo", [fifo])
    on_exit(fn -> {_out, 0} = System.cmd("/bin/sh", ["-c", ~s(: <> "$0"), fifo]) end)
    Port.open({:spawn_executable, "/bin/cat"}, [:binary, :exit_status, args: [fifo]])
  end

  describe "the command" do
    # The words of the three real commands, in shape: two found nothing newer, one updated.
    @said %{
      "claude" => {
        "Current version: 9.9.9\nChecking for updates to latest version…\n" <>
          "Claude Code is up to date (9.9.9)",
        "Current version: 9.9.9 Checking for updates to latest version… " <>
          "Claude Code is up to date (9.9.9)"
      },
      "codex" => {
        "\nUpdating Codex via `sh -c 'an invented line'`...\n" <>
          "==> Updating Codex CLI from 9.8.0 to 9.9.9\nCodex CLI 9.9.9 installed successfully.",
        "Updating Codex via `sh -c 'an invented line'`... " <>
          "==> Updating Codex CLI from 9.8.0 to 9.9.9 Codex CLI 9.9.9 installed successfully."
      },
      "antigravity" => {
        "⟳ Checking for updates... (current version 9.9.9)\n" <>
          "✓ You are already on the latest version.",
        "⟳ Checking for updates... (current version 9.9.9) " <>
          "✓ You are already on the latest version."
      }
    }

    test "of each shipped harness is its own, and what it said last comes with the row", ctx do
      for {vendor, {printed, said}} <- @said do
        write(ctx.home, update: "cat <<'E'\n#{printed}\nE")
        view = pressed!(vendor, ctx, checked(ctx, "9.9.9"))
        assert %{"kind" => "harness_update", "target" => ^vendor} = view

        assert %{"status" => "completed", "result" => row} = ended!(view, ctx)
        assert read(ctx.home, "asked") == "update"

        assert row == %{
                 "vendor" => vendor,
                 "state" => "ready",
                 "ready" => true,
                 "recovery" => "host",
                 "version" => "9.9.9",
                 "billing" => "subscription",
                 "checked_at" => 1_767_139_200,
                 "update_message" => said
               }
      end
    end

    # The harness is checked by its own program, which is another one by now.
    test "is the one the harness names, and the check after it finds the new version", ctx do
      write(ctx.home, update: ~S(echo "paper 3.2.0" >"$HOME/version"))
      done = "paper" |> pressed!(ctx) |> ended!(ctx)

      assert %{"status" => "completed", "phase" => nil, "result" => row} = done
      assert read(ctx.home, "asked") == "self-update"
      assert %{"vendor" => "paper", "version" => "3.2.0", "state" => "signed_out"} = row
      refute Map.has_key?(row, "update_message")
    end

    test "gets the environment of a launch, the home folder and a closed input", ctx do
      write(ctx.home,
        update: """
        env >"$HOME/env"
        pwd -P >"$HOME/at"
        if read -r _line; then echo open; else echo closed; fi >"$HOME/input"
        """
      )

      "paper" |> pressed!(ctx, checked(ctx, "3.1.4")) |> ended!(ctx)

      {:ok, launch} = Native.plan("paper", @program, [], ctx.coding)
      told = ctx.home |> read("env") |> String.split("\n")
      assert launch.env["PATH"] =~ "/usr/bin"
      for {name, value} <- launch.env, do: assert("#{name}=#{value}" in told, name)

      assert read(ctx.home, "input") == "closed"
      {at, 0} = System.cmd("/bin/sh", ["-c", "pwd -P"], cd: ctx.home)
      assert read(ctx.home, "at") == String.trim(at)
    end

    test "says what it is at: updating, and then checking", ctx do
      test = self()

      check = fn vendor, _opts ->
        send(test, {:checking, self()})

        receive do
          :go -> %{vendor: vendor, state: :missing, ready: false, recovery: :host}
        end
      end

      port = up!(ctx.home)
      write(ctx.home, update: ~S(exec 3>"$HOME/up"; echo up >&3; read -r _go <"$HOME/go"))
      {_out, 0} = System.cmd("mkfifo", [Path.join(ctx.home, "go")])
      opts = Keyword.update!(ctx.opts, :coding, &Keyword.put(&1, :check, check))
      view = pressed!("paper", ctx, opts)

      assert_receive {^port, {:data, "up\n"}}, @wait_ms
      assert {:ok, %{"phase" => "updating"}} = Jobs.get(view["job_id"], ctx.jobs)

      {_out, 0} =
        System.cmd("/bin/sh", ["-c", ~s(echo go >"$1"), "sh", Path.join(ctx.home, "go")])

      assert_receive {:checking, checker}, @wait_ms
      assert {:ok, %{"phase" => "checking"}} = Jobs.get(view["job_id"], ctx.jobs)
      send(checker, :go)
      assert %{"status" => "completed"} = ended!(view, ctx)
    end
  end

  describe "a command that ends badly" do
    @key "sk-ant-api03-" <> String.duplicate("q", 40)

    test "fails the job with what it said last, its keys hidden, and nothing is checked", ctx do
      test = self()
      check = fn _vendor, _opts -> send(test, :checked) end
      opts = Keyword.update!(ctx.opts, :coding, &Keyword.put(&1, :check, check))

      write(ctx.home,
        update: """
        echo 'Checking for updates'
        echo 'Error: package-manager installs update through it (#{@key})' >&2
        exit 3
        """
      )

      log =
        capture_log(fn -> send(test, {:done, "paper" |> pressed!(ctx, opts) |> ended!(ctx)}) end)

      assert_received {:done, done}
      assert %{"status" => "failed", "phase" => "updating", "result" => nil} = done
      assert %{"code" => "unavailable", "sentence" => sentence} = done["failure"]

      assert sentence =~
               ~r/\APaper Harness did not update\. The last thing it said: Checking for updates Error: package-manager installs update through it \(\S+\)\z/

      refute sentence =~ @key
      refute_received :checked
      assert log =~ "paper"
      refute log =~ "package-manager"
    end

    test "keeps the end of what it said, at most 500 bytes of it", ctx do
      write(ctx.home, update: "printf 'more %.0s' $(seq 300); echo 'and why.'; exit 1")
      done = "paper" |> pressed!(ctx) |> ended!(ctx)
      [_lead, said] = String.split(done["failure"]["sentence"], "said: ")
      assert byte_size(said) <= 500 and byte_size(said) > 400
      assert String.ends_with?(said, "more and why.")
    end

    test "that said nothing fails it with the sentence alone", ctx do
      write(ctx.home, update: "exit 1")

      assert %{"code" => "unavailable", "sentence" => "Paper Harness did not update."} =
               ("paper" |> pressed!(ctx) |> ended!(ctx))["failure"]
    end

    test "and writes on without an end is stopped with all it started", ctx do
      port = up!(ctx.home)
      flood = "dd if=/dev/zero bs=65536 count=48 2>/dev/null\n"
      write(ctx.home, update: String.replace(@stays, "echo up >&3\n", "echo up >&3\n" <> flood))
      done = "paper" |> pressed!(ctx) |> ended!(ctx)

      assert done["failure"] == %{
               "code" => "unavailable",
               "sentence" =>
                 "Paper Harness did not update. Its update command wrote more than Fermix " <>
                   "reads, so Fermix stopped it."
             }

      assert_receive {^port, {:exit_status, 0}}, @wait_ms
    end

    test "or cannot be started says so, and the log says why", ctx do
      gone = start_supervised!({WorkerManager, name: nil}, id: :gone)
      stop_supervised!(:gone)
      opts = Keyword.update!(ctx.opts, :coding, &Keyword.put(&1, :worker, gone))
      test = self()

      log =
        capture_log(fn -> send(test, {:done, "paper" |> pressed!(ctx, opts) |> ended!(ctx)}) end)

      assert_received {:done, done}

      assert done["failure"] == %{
               "code" => "unavailable",
               "sentence" =>
                 "Paper Harness did not update. Fermix could not run its update command to " <>
                   "the end; Fermix's log says why."
             }

      assert log =~ "worker_unavailable"
    end
  end

  describe "the end of a job" do
    # A second press of the same row waits for the first. Another harness's does not.
    test "a second press is busy, and a cancel stops the command and what it started", ctx do
      port = up!(ctx.home)
      write(ctx.home, update: @stays)
      view = pressed!("paper", ctx)
      assert_receive {^port, {:data, "up\n"}}, @wait_ms

      assert press("paper", ctx.opts) == {:error, :busy, %{"operation" => "harness_update"}}

      write(ctx.home, update: "exit 1")
      assert %{"status" => "failed"} = "codex" |> pressed!(ctx) |> ended!(ctx)

      assert {:ok, %{"status" => "cancelled", "failure" => nil}} =
               Jobs.cancel(view["job_id"], ctx.jobs)

      # The job is over only once the worker says that the command is.
      assert %{active: 0} = WorkerManager.status(ctx.coding[:worker])
      assert_receive {^port, {:exit_status, 0}}, @wait_ms
      assert %{"status" => "failed"} = "paper" |> pressed!(ctx) |> ended!(ctx)
    end

    # The deadline is the job family's own, and is given to it here by hand.
    test "at the end of its ten minutes it is stopped the same way", ctx do
      port = up!(ctx.home)
      write(ctx.home, update: @stays)
      view = pressed!("paper", ctx)
      assert view["budget_ms"] == 600_000
      assert_receive {^port, {:data, "up\n"}}, @wait_ms

      send(ctx.jobs[:server], {:deadline, view["job_id"]})
      assert %{"status" => "timed_out", "phase" => "updating"} = done = ended!(view, ctx)
      assert %{"code" => "timed_out"} = done["failure"]
      assert %{active: 0} = WorkerManager.status(ctx.coding[:worker])
      assert_receive {^port, {:exit_status, 0}}, @wait_ms
    end

    # The job's deadline is the one that ends an update, so the worker's own limit for the
    # command comes after it. The test stands in for the worker, and is asked for the launch.
    test "and no limit of the worker comes before them", ctx do
      opts = Keyword.update!(ctx.opts, :coding, &Keyword.put(&1, :worker, self()))

      capture_log(fn ->
        view = pressed!("paper", ctx, opts)
        assert_receive {:"$gen_call", from, {:launch, launch, _lease}}, @wait_ms
        assert launch.timeout_ms > view["budget_ms"]
        assert %{mode: "probe", max_output_bytes: 2_097_152} = launch

        GenServer.reply(from, {:error, :worker_unavailable})
        assert %{"status" => "failed"} = ended!(view, ctx)
      end)
    end

    # The stop is there before the worker's answer is, and the job takes the answer first.
    test "a stop in the moment the command is over is heeded too", ctx do
      opts = Keyword.update!(ctx.opts, :coding, &Keyword.put(&1, :worker, self()))

      capture_log(fn ->
        pressed!("paper", ctx, opts)
        assert_receive {:"$gen_call", {job, _tag} = from, {:launch, _spec, _lease}}, @wait_ms
        watched = Process.monitor(job)
        Process.exit(job, :shutdown)
        GenServer.reply(from, {:error, :worker_unavailable})
        assert_receive {:DOWN, ^watched, :process, ^job, :shutdown}, @wait_ms
      end)
    end

    test "an update whose check cannot be made says that it ran", ctx do
      write(ctx.home, update: "exit 0")
      marks = Path.join(ctx.home, "marks.db")
      File.write!(marks, "not a database, and far too short to be one")
      opts = checked(ctx, "3.1.4") |> Keyword.put(:sign_in, path: marks)
      test = self()

      capture_log(fn -> send(test, {:done, "paper" |> pressed!(ctx, opts) |> ended!(ctx)}) end)
      assert_received {:done, done}
      assert %{"status" => "failed", "phase" => "checking"} = done
      assert %{"code" => "unavailable", "sentence" => sentence} = done["failure"]

      assert sentence =~
               "Paper Harness's update command ran, but Fermix could not check the harness after it."
    end
  end

  describe "a press that starts nothing" do
    setup ctx do
      write(ctx.home, update: "exit 0")
      :ok
    end

    defp started_nothing(ctx) do
      assert {:ok, []} = Jobs.list(ctx.jobs)
      refute File.exists?(Path.join(ctx.home, "asked"))
    end

    test "on a harness that names no update command", ctx do
      assert press("pencil", ctx.opts) ==
               {:error, :unavailable,
                %{
                  "capability" => "coding_agents",
                  "sentence" =>
                    "Pencil Harness has no update command that Fermix can run. Update it on " <>
                      "that computer, then check again."
                }}

      started_nothing(ctx)
    end

    test "on a harness that is not installed", ctx do
      opts =
        Keyword.update!(
          ctx.opts,
          :coding,
          &Keyword.put(&1, :find_executable, fn _name -> nil end)
        )

      assert press("paper", opts) ==
               {:error, :unavailable,
                %{
                  "capability" => "coding_agents",
                  "sentence" => "Install the coding CLI on the selected computer and check again."
                }}

      started_nothing(ctx)
    end

    test "for a computer that is not this one", ctx do
      assert press("paper", ctx.opts, %{"executor_id" => "shed"}) ==
               {:error, :unavailable,
                %{
                  "capability" => "coding_agents",
                  "sentence" => "Check the selected computer and try again."
                }}

      started_nothing(ctx)
    end

    # A request names a harness and a computer. Nothing in it can say what runs.
    test "with a field it does not take, one left out or one of the wrong form", ctx do
      for {field, params} <- [
            {"command", %{"command" => "rm"}},
            {"args", %{"args" => ["--version"]}},
            {"version", %{"version" => "3.2.0"}},
            {"url", %{"url" => "https://example.test/install.sh"}},
            {"vendors", %{"vendors" => ["paper"]}},
            {"vendor", %{"vendor" => nil}},
            {"vendor", %{"vendor" => ["paper"]}},
            {"vendor", %{"vendor" => "scissors"}},
            {"vendor", %{"vendor" => ChalkHarness.name()}},
            {"coding_v", %{"coding_v" => nil}},
            {"coding_v", %{"coding_v" => 2}},
            {"executor_id", %{"executor_id" => nil}},
            {"executor_id", %{"executor_id" => ""}},
            {"executor_id", %{"executor_id" => String.duplicate("g", 129)}}
          ] do
        assert press("paper", ctx.opts, params) ==
                 {:error, :invalid_params, %{"field" => field}},
               inspect(params)
      end

      started_nothing(ctx)
    end
  end

  # The goldens an app vendors, held to what a press answers. The engine's own times and ids
  # are in no golden's place, so those three are taken from the job itself.
  describe "the contract" do
    @priv Application.app_dir(:fermix_core, "priv/management")
    @of_the_job ~w(job_id started_at finished_at)

    setup do
      %{schema: @priv |> Path.join("protocol.schema.json") |> File.read!() |> Jason.decode!()}
    end

    defp golden(file, name) do
      @priv
      |> Path.join("fixtures/#{file}.jsonl")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)
      |> Enum.find(&(&1["name"] == name)) || flunk("there is no golden #{name}")
    end

    defp told(name), do: golden("success", name)["response"]["result"]
    defp as_told(view), do: Map.drop(view, @of_the_job)
    defp errors(value, name, schema), do: WireSchema.errors(value, WireSchema.ref(name), schema)

    test "a press and its answer are the goldens'", ctx do
      write(ctx.home, update: "exit 0")
      asked = golden("requests", "coding_agents_update")["frame"]["params"]
      assert errors(asked, "coding_agents_update_params", ctx.schema) == []
      view = pressed!(asked["vendor"], ctx, checked(ctx, "9.9.9"))

      # The golden is a moment later, when the command runs.
      assert %{view | "phase" => "updating"} |> as_told() ==
               as_told(told("coding_agents_update"))

      assert errors(view, "coding_agents_update_result", ctx.schema) == []
      ended!(view, ctx)
    end

    test "an update that ended well is the row of a check and what the command said", ctx do
      expected = told("job_get_coding_update_completed")
      row = expected["result"]
      write(ctx.home, update: "echo '#{row["update_message"]}'")

      check = fn "codex", _opts ->
        %{vendor: "codex", state: :ready, ready: true, recovery: :device_code}
        |> Map.merge(%{version: row["version"], account_label: row["account_label"]})
        |> Map.merge(%{billing: :subscription, checked_at: row["checked_at"]})
      end

      opts = Keyword.update!(ctx.opts, :coding, &Keyword.put(&1, :check, check))
      done = "codex" |> pressed!(ctx, opts) |> ended!(ctx)

      assert as_told(done) == as_told(expected)
      assert errors(done, "job_get_result", ctx.schema) == []
      checked = Map.delete(done["result"], "update_message")
      assert errors(checked, "codingAccount", ctx.schema) == []
    end

    test "one that ended badly has the sentence the golden has", ctx do
      expected = told("job_get_coding_update_failed")
      [_lead, said] = String.split(expected["failure"]["sentence"], "The last thing it said: ")
      write(ctx.home, update: "echo '#{said}' >&2; exit 1")
      done = "claude" |> pressed!(ctx) |> ended!(ctx)

      assert as_told(done) == as_told(expected)
      assert errors(done, "job_get_result", ctx.schema) == []
    end

    test "a job's target is a harness's name for an update, and stays a closed list for the rest",
         ctx do
      view = told("coding_agents_update")

      for {kind, target, taken?} <- [
            {"harness_update", "paper", true},
            {"harness_update", nil, false},
            {"harness_update", "Paper Harness", false},
            {"capability_install", "meetbot", true},
            {"capability_install", "paper", false},
            {"browser_install", "browser", true},
            {"provider_probe", nil, true},
            {"provider_probe", "paper", false}
          ] do
        faults = errors(%{view | "kind" => kind, "target" => target}, "jobView", ctx.schema)
        assert {kind, target, faults == []} == {kind, target, taken?}
      end
    end

    test "a request says a harness and a computer, and nothing else is in its form", ctx do
      asked = golden("requests", "coding_agents_update")["frame"]["params"]

      for {why, params} <- [
            {"a command", Map.put(asked, "command", "update")},
            {"no harness", Map.delete(asked, "vendor")},
            {"no computer", Map.delete(asked, "executor_id")},
            {"no version of Code", Map.delete(asked, "coding_v")},
            {"a name that is none", %{asked | "vendor" => "../codex"}}
          ] do
        refute errors(params, "coding_agents_update_params", ctx.schema) == [], why
      end
    end
  end

  # Every line of the apps' own code that could start an update, or hand on a request for one:
  # no tool the seeder can register is there, no request of Code, no channel, no job and no
  # page. The next one that is adds a line here, and has to say why.
  describe "the whole surface" do
    @apps ~w(fermix_core fermix_coding fermix_channels fermix_web fermix_opik)
    @core "apps/fermix_core/lib/fermix_core/"
    @daemon "apps/fermix_core/lib/fermix/cli/daemon.ex"

    @where %{
      # The router starts it. The daemon refuses it in its words, before anything is started.
      "HarnessUpdate.start" => [@core <> "management/router.ex"],
      "HarnessUpdate" => [
        @daemon,
        @core <> "management/harness_update.ex",
        @core <> "management/router.ex"
      ],
      # The request by its name, and who can hand the router one by any name.
      "coding_agents.update" => [
        @daemon,
        @core <> "management/placement.ex",
        @core <> "management/protocol.ex",
        @core <> "management/router.ex"
      ],
      "Management.Router" => [
        @daemon,
        @core <> "management/diagnostics.ex",
        @core <> "management/router.ex"
      ],
      # The job by its kind.
      "harness_update" => [
        @core <> "management/harness_update.ex",
        @core <> "management/jobs.ex"
      ],
      # The command: each harness's answer, the updater, and the row that says there is one.
      "update_command" => [
        @core <> "coding/harness.ex",
        @core <> "coding/harness/antigravity.ex",
        @core <> "coding/harness/claude.ex",
        @core <> "coding/harness/codex.ex",
        @core <> "management/detect.ex",
        @core <> "management/harness_update.ex"
      ]
    }

    test "has one door, the management request, and no tool stands at it" do
      found = Enum.flat_map(@apps, fn app -> app |> sources() |> Enum.flat_map(&said_in/1) end)
      told = Enum.group_by(found, &elem(&1, 0), &elem(&1, 1))
      assert Map.new(told, fn {word, files} -> {word, Enum.sort(files)} end) == @where

      tools = Enum.map(BuiltinSeeder.builtin_tool_modules(), &source_of/1)
      assert length(tools) > 60
      at_the_door = Enum.flat_map(@where, &elem(&1, 1))
      for tool <- tools, do: refute(tool in at_the_door, tool)
    end

    defp sources(app) do
      TestSourceScan.umbrella_root()
      |> Path.join("apps/#{app}/lib")
      |> TestSourceScan.files_under([".ex"])
    end

    # The words that a file's code says, prose left out. Most files say none at all, and are
    # not read line by line.
    defp said_in(path) do
      source = TestSourceScan.read!(path)
      words = Map.keys(@where)
      if String.contains?(source, words), do: in_code(source, words, path), else: []
    end

    defp in_code(source, words, path) do
      code = source |> TestSourceScan.code_lines() |> Enum.map_join("\n", &elem(&1, 1))
      file = TestSourceScan.relative_path(path)
      for word <- words, String.contains?(code, word), do: {word, file}
    end

    defp source_of(module) do
      source = Keyword.fetch!(module.module_info(:compile), :source)
      source |> to_string() |> TestSourceScan.relative_path()
    end
  end

  describe "a harness's row" do
    defp rows(opts) do
      request = %{request_id: "r", protocol_version: 2, method: "setup.detect"}
      params = %{"targets" => ["harness_vendors"]}
      {:ok, answer} = Router.route(Map.put(request, :params, params), operation_opts: opts)
      Map.new(hd(answer["results"])["vendors"], &{&1["vendor"], &1["update_confirm"]})
    end

    test "has the sentence an app asks first, or null where there is no action", ctx do
      asks = &"Updating #{&1} may interrupt sessions that are working on that computer."

      assert rows(ctx.opts) == %{
               "claude" => asks.("Claude Code"),
               "codex" => asks.("Codex"),
               "antigravity" => asks.("Antigravity"),
               "paper" => asks.("Paper Harness"),
               "pencil" => nil
             }

      absent = put_in(ctx.opts, [:probes, :harness_vendors], fn -> detected(false) end)
      assert absent |> rows() |> Map.values() |> Enum.uniq() == [nil]
    end
  end
end
